import Foundation

/// A game definition from a `NativeXRPackage`, as far as starting it needs.
public struct NativeGameDefinition: Sendable, Hashable, Decodable {
    public struct Launch: Sendable, Hashable, Decodable {
        public var steamAppID: UInt32
        /// The app inside the game's Steam folder.
        public var app: String
        public var arguments: [String]
        /// The game's own settings, in the home folder, which may hold a resolution.
        public var settingsFile: String?

        enum CodingKeys: String, CodingKey {
            case app, arguments
            case steamAppID = "steam_app_id"
            case settingsFile = "settings_file"
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            steamAppID = try c.decode(UInt32.self, forKey: .steamAppID)
            app = try c.decode(String.self, forKey: .app)
            arguments = try c.decodeIfPresent([String].self, forKey: .arguments) ?? []
            settingsFile = try c.decodeIfPresent(String.self, forKey: .settingsFile)
        }
    }

    public struct Build: Sendable, Hashable, Decodable {
        public var uuid: String
        public var note: String?
    }

    public static let schema = "threshold-xr/native-game-definition-1"

    public var schema: String
    public var name: String
    public var bundleID: String
    public var executable: String
    public var launch: Launch
    /// The builds it was checked with; none means any.
    public var builds: [Build]

    enum CodingKeys: String, CodingKey {
        case schema, name, executable, launch, builds
        case bundleID = "bundle_id"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schema = try c.decode(String.self, forKey: .schema)
        name = try c.decode(String.self, forKey: .name)
        bundleID = try c.decode(String.self, forKey: .bundleID)
        executable = try c.decode(String.self, forKey: .executable)
        launch = try c.decode(Launch.self, forKey: .launch)
        builds = try c.decodeIfPresent([Build].self, forKey: .builds) ?? []
        guard schema == Self.schema, !executable.contains("/"), !launch.app.hasPrefix("/"),
              !launch.app.split(separator: "/").contains("..") else {
            throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "Not a native game definition."))
        }
    }
}

/// A game the package knows and Steam has installed.
public struct NativeGame: Sendable, Hashable, Identifiable {
    public var id: String
    public var definition: NativeGameDefinition
    public var installFolder: URL
    /// Whether Steam records it as installed. Its files can outlast the record.
    public var isListedBySteam = true
    public var package: NativeXRPackage

    public var app: URL { installFolder.appending(path: definition.launch.app) }
    public var executable: URL { app.appending(path: "Contents/MacOS/\(definition.executable)") }

    /// Where the game's headset menu also saves.
    public func profileURL(context: DiscoveryContext) -> URL {
        context.support("Native Games/\(definition.bundleID).json")
    }

    /// The package's games that are installed, by name.
    public static func installed(_ package: NativeXRPackage, context: DiscoveryContext) throws -> [NativeGame] {
        let steam = SteamLibrary.root(context: context)
        let apps = SteamLibrary.installedApps(steam: steam)
        return try package.manifest.games.compactMap { id in
            let definition = try JSONDecoder().decode(NativeGameDefinition.self, from: Data(contentsOf: package.definition(of: id)))
            if let app = apps[definition.launch.steamAppID] {
                return NativeGame(id: id, definition: definition, installFolder: app.folder, package: package)
            }
            guard let folder = unlistedFolder(of: definition, steam: steam) else { return nil }
            return NativeGame(id: id, definition: definition, installFolder: folder, isListedBySteam: false, package: package)
        }
        .sorted { $0.definition.name.localizedCaseInsensitiveCompare($1.definition.name) == .orderedAscending }
    }

    /// A game folder in Steam's libraries holding the game's own app.
    private static func unlistedFolder(of definition: NativeGameDefinition, steam: URL) -> URL? {
        for library in SteamLibrary.libraries(steam: steam) {
            for folder in FileProbe.directoryContents(library.appending(path: "steamapps/common")) {
                let info = FileProbe.readPlist(folder.appending(path: "\(definition.launch.app)/Contents/Info.plist"))
                if info?["CFBundleIdentifier"] as? String == definition.bundleID { return folder }
            }
        }
        return nil
    }

    /// What prevents it starting, found by reading the package and the game.
    func problems(context: DiscoveryContext) -> [String] {
        var problems: [String] = []
        do { try package.verify(game: id) } catch { problems.append(error.localizedDescription) }
        let info = FileProbe.readPlist(app.appending(path: "Contents/Info.plist"))
        if info?["CFBundleIdentifier"] as? String != definition.bundleID {
            problems.append("the installed app is not the one expected (\(app.lastPathComponent))")
        } else if !definition.builds.isEmpty {
            let uuid = MachOImage.uuid(executable)
            if !definition.builds.contains(where: { $0.uuid.uppercased() == uuid }) {
                problems.append("this version of the game is not supported yet (build \(uuid ?? "unknown"))")
            }
        }
        let runtime = SelectedRuntime.read(context: context)
        if let json = runtime.runtimeJSON, !FileProbe.exists(json) { problems.append("the selected build's OpenXR runtime is missing (\(json.path))") }
        if loader(runtime, context: context) == nil { problems.append("no OpenXR loader was found") }
        return problems
    }

    private func loader(_ runtime: SelectedRuntime, context: DiscoveryContext) -> URL? {
        if let selected = runtime.loader { return FileProbe.exists(selected) ? selected : nil }
        return ComponentDiscovery(context: context).openXRLoader().location.map { URL(fileURLWithPath: $0) }
    }

    /// The environment the probe needs, and nothing of Threshold XR's own.
    func environment(profile: NativeGameProfile, context: DiscoveryContext) -> [String: String] {
        let runtime = SelectedRuntime.read(context: context)
        let steam = String(definition.launch.steamAppID)
        var environment = [
            "SteamAppId": steam, "SteamGameId": steam,
            "DYLD_INSERT_LIBRARIES": package.library.path,
            "THRESHOLD_NATIVE_GAME_FILE": package.definition(of: id).path,
            "THRESHOLD_NATIVE_PROFILE_FILE": profileURL(context: context).path,
            // Until the game quits.
            "THRESHOLD_NATIVE_XR_FRAMES": "0",
            "THRESHOLD_NATIVE_RESOLUTION": resolution(profile, context: context).text,
        ]
        if let json = runtime.runtimeJSON { environment["XR_RUNTIME_JSON"] = json.path }
        if let loader = loader(runtime, context: context) { environment["UE_OPENXR_LOADER_LIBRARY"] = loader.path }
        return environment
    }

    func arguments(profile: NativeGameProfile, context: DiscoveryContext) -> [String] {
        let size = resolution(profile, context: context)
        return ["-windowed", "-ResX=\(size.width)", "-ResY=\(size.height)"] + definition.launch.arguments + ["-norhithread"]
    }

    /// The player's choice, the game's own saved resolution, or 1600 × 900.
    public func resolution(_ profile: NativeGameProfile, context: DiscoveryContext) -> NativeGameResolution {
        profile.resolution ?? savedResolution(context: context) ?? .standard
    }

    public func savedResolution(context: DiscoveryContext) -> NativeGameResolution? {
        guard let file = definition.launch.settingsFile,
              let text = try? String(contentsOf: context.home(file), encoding: .utf8) else { return nil }
        func value(_ axis: String) -> Int? {
            text.split(whereSeparator: \.isNewline).first { $0.hasPrefix("ResolutionSize\(axis)=") }
                .flatMap { Int($0.dropFirst("ResolutionSize\(axis)=".count)) }
        }
        guard let width = value("X"), let height = value("Y") else { return nil }
        return NativeGameResolution(width: width / 2 * 2, height: height)
    }

    func target(context: DiscoveryContext) -> LaunchTarget {
        let profile = (try? NativeGameProfile.read(profileURL(context: context))) ?? NativeGameProfile()
        var target = LaunchTarget(id: "native.\(id)", title: definition.name, subtitle: "Mac game in the headset",
                                  systemImage: "gamecontroller.fill", url: app, kind: .nativeGame,
                                  arguments: arguments(profile: profile, context: context),
                                  environment: environment(profile: profile, context: context),
                                  openXRApplicationName: definition.name)
        target.nativeGame = self
        target.steamAppID = definition.launch.steamAppID
        target.steamInstallFolder = installFolder
        target.hostProcessName = definition.executable
        target.unavailableReasons = problems(context: context)
        // Intro videos and shader compilation come before its session.
        target.clientTimeout = 180
        target.stopGracePeriod = 15
        return target
    }
}

/// The game's window, both eyes side by side.
public struct NativeGameResolution: Sendable, Equatable, Hashable {
    public var width: Int
    public var height: Int

    public static let standard = NativeGameResolution(width: 1600, height: 900)!

    /// Nil when the probe would refuse it.
    public init?(width: Int, height: Int) {
        guard width.isMultiple(of: 2), (640...8192).contains(width), (320...8192).contains(height) else { return nil }
        self.width = width
        self.height = height
    }

    public init?(_ text: String) {
        let parts = text.split(separator: "x", omittingEmptySubsequences: false).map { Int($0) }
        guard parts.count == 2, let width = parts[0], let height = parts[1] else { return nil }
        self.init(width: width, height: height)
    }

    public var text: String { "\(width)x\(height)" }
}

enum MachOImage {
    /// The UUID `dwarfdump --uuid` prints for a thin 64-bit Mach-O file.
    static func uuid(_ url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 64 * 1024), data.count >= 32 else { return nil }
        func word(_ at: Int) -> UInt32? {
            guard at >= 0, at + 4 <= data.count else { return nil }
            return (0..<4).reduce(UInt32(0)) { $0 | UInt32(data[data.startIndex + at + $1]) << (8 * UInt32($1)) }
        }
        guard word(0) == 0xfeed_facf, let commands = word(16) else { return nil }
        var at = 32
        for _ in 0..<min(commands, 4096) {
            guard let command = word(at), let size = word(at + 4), size >= 8 else { return nil }
            if command == 0x1b, size >= 24, at + 24 <= data.count {
                let bytes = [UInt8](data[(data.startIndex + at + 8)..<(data.startIndex + at + 24)])
                return bytes.withUnsafeBytes { NSUUID(uuidBytes: $0.bindMemory(to: UInt8.self).baseAddress!).uuidString }
            }
            at += Int(size)
        }
        return nil
    }
}
