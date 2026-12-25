import Foundation

/// The NotProton settings Threshold XR recommends for a Steam game with VR of its own, so it can be
/// played without editing launch options (docs/game-setup.md).
///
/// Each plugin option the game needs is copied into an entry limited to that game, and those entries are
/// turned on for it. The player's own launch options or preset take over completely when they already
/// choose Threshold XR's options.
public struct RecommendedSettings: Sendable, Hashable {
    /// One game in `Resources/VRGames/vr-games.json`.
    public struct Game: Sendable, Hashable, Decodable {
        public var steamAppID: UInt32
        public var name: String
        /// The plugin's options to turn on, without their `NOTPROTON_THRESHOLD_XR_`.
        public var options: [String]
        /// Runner files the game needs beyond those options' own, such as a fixed Wine DLL.
        public var variants: [String]?
        public var dllOverrides: String?
        public var env: [String: String]
        /// Which of the game's own start choices in Steam to use, when it isn't the first.
        public var steamChoice: SteamChoice?
        /// Lines for the game's own settings file, for what it would otherwise need start arguments for.
        public var settingsFile: SettingsFile?
        /// Not confirmed in a headset yet: off, and only offered with developer options, until it is.
        public var trial: Bool?
        /// When and how these settings were last seen working.
        public var tested: String

        public var isTrial: Bool { trial ?? false }
        /// Vulkan and OpenGL games reach the headset through KosmicKrisp.
        var needsKosmicKrisp: Bool { options.contains("VULKAN") || options.contains("OPENGL") }

        enum CodingKeys: String, CodingKey {
            case name, options, variants, env, trial, tested
            case steamAppID = "steam_app_id"
            case dllOverrides = "dll_overrides"
            case steamChoice = "steam_choice"
            case settingsFile = "settings_file"
        }
    }

    public struct SteamChoice: Sendable, Hashable, Decodable {
        /// The launch entry's type in Steam's app info, as `steam://launch/<appid>/<type>` takes it.
        public var type: String
        /// What Steam calls it.
        public var name: String
    }

    /// A script the game runs at startup. Our lines go first, so the player's own still win.
    public struct SettingsFile: Sendable, Hashable, Decodable {
        /// Its name in the game's folder.
        public var path: String
        public var comment: String
        public var lines: [String]

        private var block: String {
            ([comment + " Threshold XR's settings: change them under VR Settings in Threshold XR."] + lines
                + [comment + " End of Threshold XR's settings."]).map { $0 + "\n" }.joined()
        }

        /// Adds or removes our lines and leaves every other byte alone. A file that only held ours is removed.
        func apply(_ isOn: Bool, in folder: URL) throws {
            let file = folder.appending(path: path)
            guard FileProbe.symlinkDestination(file) == nil else { throw ReleaseError.invalid("\(path) is a symbolic link.") }
            // Latin-1 maps every byte to itself, whatever the file's encoding.
            let old = FileProbe.exists(file) ? String(data: try Data(contentsOf: file), encoding: .isoLatin1) : nil
            var text = old ?? ""
            let start = comment + " Threshold XR's settings:", end = comment + " End of Threshold XR's settings.\n"
            if let from = text.range(of: start), let to = text.range(of: end, range: from.upperBound..<text.endIndex) {
                text.removeSubrange(from.lowerBound..<to.upperBound)
            }
            if isOn { text = block + text }
            if text == (old ?? "") { return }
            if text.isEmpty { return try FileManager.default.removeItem(at: file) }
            guard let data = text.data(using: .isoLatin1) else { throw ReleaseError.invalid("\(path) can't be changed.") }
            try data.write(to: file, options: .atomic)
        }
    }

    private struct List: Decodable {
        var schema: String
        var games: [Game]
    }

    static func decode(_ data: Data) throws -> [Game] {
        let list = try JSONDecoder().decode(List.self, from: data)
        func line(_ text: String) -> Bool { !text.isEmpty && !text.contains { $0.isNewline } }
        func option(_ name: String) -> Bool { name.wholeMatch(of: /[A-Z][A-Z0-9_]*/) != nil }
        guard list.schema == "threshold-xr/vr-games-1", Set(list.games.map(\.steamAppID)).count == list.games.count,
              list.games.allSatisfy({ game in
                  game.steamAppID > 0 && line(game.name) && line(game.tested) && game.options.allSatisfy(option)
                      && (game.variants ?? []).allSatisfy(ReleaseRepository.token) && (game.dllOverrides.map(line) ?? true)
                      && game.env.allSatisfy { option($0.key) && line($0.value) }
                      && (game.steamChoice.map { ReleaseRepository.token($0.type) && line($0.name) } ?? true)
                      && (game.settingsFile.map { ReleaseRepository.token($0.path) && !$0.path.hasPrefix(".") && line($0.comment)
                          && !$0.lines.isEmpty && $0.lines.allSatisfy { line($0) && $0.allSatisfy(\.isASCII) } } ?? true)
              })
        else { throw ReleaseError.invalid("The list of VR games is not valid.") }
        return list.games
    }

    /// The games in this app, by Steam app ID.
    public static let bundled: [UInt32: Game] = {
        guard let file = Bundle.module.url(forResource: "vr-games", withExtension: "json", subdirectory: "VRGames"),
              let games = try? decode(Data(contentsOf: file)) else { return [:] }
        return Dictionary(uniqueKeysWithValues: games.map { ($0.steamAppID, $0) })
    }()

    /// What the player chose for a game. Games they never changed aren't recorded.
    public struct Choice: Codable, Sendable, Equatable {
        public var isOn = true
        public var foveation = true
        public init() {}
    }

    public enum Status: Sendable, Equatable {
        /// The next start uses the recommended settings. The note is something the player may need to do.
        case inUse(note: String?)
        case off
        /// The game's Steam launch options already choose Threshold XR's settings.
        case ownLaunchOptions
        /// The player saved a Windows XR preset for the game.
        case ownPreset
        case unavailable(String)

        public var summary: String {
            switch self {
            case .inUse: "Uses the settings we tested for this game."
            case .off: "Recommended settings are off for this game."
            case .ownLaunchOptions: "Uses your own Steam launch options instead of the recommended settings."
            case .ownPreset: "Uses your own Windows XR preset instead of the recommended settings."
            case let .unavailable(problem): problem
            }
        }
        /// What stops the game or needs doing first, if anything.
        public var attention: String? {
            switch self {
            case let .inUse(note): note
            case let .unavailable(problem): problem
            case .off, .ownLaunchOptions, .ownPreset: nil
            }
        }
    }

    public let game: Game
    let home: URL
    let runsKosmicKrisp: Bool

    public init(game: Game, home: URL, runsKosmicKrisp: Bool = MacGraphics.runsKosmicKrisp) {
        self.game = game
        self.home = home
        self.runsKosmicKrisp = runsKosmicKrisp
    }

    /// The game can't start on this version of macOS, unless the player uses settings of their own.
    public var needsNewerMacOS: Bool { status() == .unavailable(MacGraphics.requirement) }

    /// Whether to list the settings: they are confirmed, turned on here, or wanted for development.
    func isOffered(showsUnreleased: Bool) -> Bool { !game.isTrial || showsUnreleased || (try? choice().isOn) == true }

    private var rows: NotProtonGameRows { NotProtonGameRows(home: home) }
    private var steam: URL { home.appending(path: "Library/Application Support/Steam") }

    // MARK: Choices

    private var choicesFile: URL { home.appending(path: "Library/Application Support/Threshold XR/Game Mods/recommended-settings.json") }

    /// A damaged file is an error, so that settings the player turned off never come back on.
    private func choices() throws -> [String: Choice] {
        guard FileProbe.exists(choicesFile) else { return [:] }
        return try JSONDecoder().decode([String: Choice].self, from: Data(contentsOf: choicesFile))
    }

    public func choice() throws -> Choice { choice(in: try choices()) }

    private func choice(in all: [String: Choice]) -> Choice {
        if let choice = all[String(game.steamAppID)] { return choice }
        var choice = Choice()
        choice.isOn = !game.isTrial
        return choice
    }

    public func choose(isOn: Bool? = nil, foveation: Bool? = nil) throws {
        NotProtonGameRows.lock.lock()
        defer { NotProtonGameRows.lock.unlock() }
        var all = try choices()
        var choice = choice(in: all)
        if let isOn { choice.isOn = isOn }
        if let foveation { choice.foveation = foveation }
        all[String(game.steamAppID)] = choice
        try FileManager.default.createDirectory(at: choicesFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(all).write(to: choicesFile, options: .atomic)
        try settle()
    }

    /// Whether the settings include foveation, so there is something to turn off.
    public var offersFoveation: Bool { game.options.contains("FOVEATION") }

    // MARK: Applying

    /// What the next start uses, without changing anything.
    public func status() -> Status {
        do { return resolve(try choice(), steam: SteamSettings.read(steam: steam)).0 } catch { return .unavailable(error.localizedDescription) }
    }

    /// Brings the game's entries up to date, removing them when something else is in charge.
    @discardableResult
    public func settle() throws -> Status {
        NotProtonGameRows.lock.lock()
        defer { NotProtonGameRows.lock.unlock() }
        let choice = try choice()
        let steam = SteamSettings.read(steam: steam)
        let (status, sections) = resolve(choice, steam: steam)
        // Never leave an entry on that isn't written.
        if sections.isEmpty { try rows.setDefaults([], appID: game.steamAppID) }
        try rows.write(sections, appID: game.steamAppID)
        try rows.setDefaults(sections.map(\.key), appID: game.steamAppID)
        // Only for a game that is installed; one on an unplugged drive is brought up to date later.
        if let file = game.settingsFile, let folder = SteamLibrary.installedApps(steam: self.steam)[game.steamAppID]?.folder {
            try file.apply(!sections.isEmpty, in: folder)
        }
        return status
    }

    private func resolve(_ choice: Choice, steam: SteamSettings) -> (Status, [NotProtonGameRows.Section]) {
        guard choice.isOn else { return (.off, []) }
        let names = steam.launchOptionNames(game.steamAppID)
        if names.contains(where: { $0.hasPrefix(NotProtonGameRows.pluginKey) || $0 == "NOTPROTON_RUNNER_VARIANT"
            || NotProtonGameRows.owns($0, appID: game.steamAppID) }) { return (.ownLaunchOptions, []) }
        // A preset that can't be read is still the player's.
        do {
            let context = DiscoveryContext(homeDirectory: home, userID: getuid(), environment: [:])
            if try NotProtonGameSettings(context: context).read(appID: game.steamAppID) != nil { return (.ownPreset, []) }
        } catch { return (.ownPreset, []) }
        if game.needsKosmicKrisp, !runsKosmicKrisp { return (.unavailable(MacGraphics.requirement), []) }
        let plugin = rows.pluginSections
        guard plugin.contains(where: { $0.key == NotProtonGameRows.pluginKey }) else {
            return (.unavailable("Install Windows support in Set Up Threshold XR to play this."), [])
        }
        if let problem = rows.notProtonProblem { return (.unavailable(problem), []) }
        do {
            let sections = try sections(plugin: plugin, foveation: choice.foveation, playerOptions: names)
            let usable = sections.first?.values("tools") ?? []
            let wanted = usable.map(toolName).joined(separator: " or ")
            if let tool = steam.compatTools[game.steamAppID], !usable.isEmpty, !usable.contains(tool) {
                return (.unavailable("Steam is set to run this game with \(toolName(tool)). Choose \(wanted) under Properties → Compatibility."), [])
            }
            let installed = rows.tools
            if !usable.isEmpty, !installed.contains(where: usable.contains) {
                return (.unavailable("This game needs \(wanted), which isn't installed."), [])
            }
            // Steam doesn't record a tool until the player picks one, so say which it must be.
            let mustChoose = steam.compatTools[game.steamAppID] == nil && !usable.isEmpty && !installed.allSatisfy(usable.contains)
            return (.inUse(note: mustChoose ? "Needs \(wanted). Choose it in Steam under Properties → Compatibility." : nil), sections)
        } catch { return (.unavailable(error.localizedDescription), []) }
    }

    /// The name Steam shows for a compatibility tool.
    private func toolName(_ id: String) -> String {
        let file = steam.appending(path: "compatibilitytools.d/\(id)/compatibilitytool.vdf")
        guard let text = try? String(contentsOf: file, encoding: .utf8), let tools = try? KeyValues.parse(text) else { return id }
        return tools["compatibilitytools"]?["compat_tools"]?[id]?["display_name"]?.string ?? id
    }

    /// The plugin's own entries for the game's options, renamed and limited to the game. They keep the
    /// plugin's order, because a later entry's variables replace an earlier one's.
    func sections(plugin: [NotProtonGameRows.Section], foveation: Bool, playerOptions: Set<String>) throws -> [NotProtonGameRows.Section] {
        let base = NotProtonGameRows.key(.vr, appID: game.steamAppID)
        let options = game.options.filter { foveation || !$0.hasPrefix("FOVEATION") }
        let wanted = [NotProtonGameRows.pluginKey] + options.map { "\(NotProtonGameRows.pluginKey)_\($0)" }
        let chosen = plugin.filter { wanted.contains($0.key) }
        guard Set(chosen.map(\.key)) == Set(wanted) else {
            throw ReleaseError.invalid("This game needs a newer Threshold XR stack. Update it in Set Up Threshold XR.")
        }
        for name in game.variants ?? [] where !installedVariants.contains(name) {
            throw ReleaseError.invalid("This game needs a newer Threshold XR stack. Update it in Set Up Threshold XR.")
        }
        // An option that can't run with a tool leaves the others half working, so the whole set needs one that suits all.
        let lists = chosen.map { $0.values("tools") }.filter { !$0.isEmpty }
        let tools = (lists.first ?? []).filter { tool in lists.allSatisfy { $0.contains(tool) } }
        guard lists.isEmpty || !tools.isEmpty else { throw ReleaseError.invalid("No installed NotProton tool can run this game in VR.") }

        return try chosen.map { section in
            let isBase = section.key == NotProtonGameRows.pluginKey
            let option = section.key.dropFirst(NotProtonGameRows.pluginKey.count)
            var lines = ["label = Threshold XR for \(game.name)\(isBase ? "" : " (\(option.dropFirst().lowercased().replacingOccurrences(of: "_", with: " ")))")",
                         "description = The settings Threshold XR recommends for this game.",
                         "section = dev", "apps = \(game.steamAppID)"]
            for field in ["depends", "variants", "requires", "stage", "stage32", "prelaunch", "postexit", "overrides"] {
                lines += section.values(field).map { value in
                    guard field == "depends" else { return "\(field) = \(value)" }
                    return "depends = \(base)\(value.dropFirst(NotProtonGameRows.pluginKey.count))"
                }
            }
            if isBase {
                lines += (game.variants ?? []).map { "variants = \($0)" }
                lines += game.dllOverrides.map { ["overrides = \($0)"] } ?? []
            }
            lines += tools.map { "tools = \($0)" }
            var env = section.values("env").filter { game.env[String($0.prefix { $0 != "=" })] == nil }
            if isBase { env += game.env.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" } }
            env.removeAll { playerOptions.contains(String($0.prefix { $0 != "=" })) }
            guard env.count <= NotProtonGameRows.maximumEnvironment else {
                throw ReleaseError.invalid("The settings for \(game.name) are more than NotProton accepts.")
            }
            return NotProtonGameRows.Section(key: base + option, lines: lines + env.map { "env = \($0)" })
        }
    }

    private var installedVariants: Set<String> {
        let file = rows.support.appending(path: "variants/threshold-xr.conf")
        return Set(NotProtonGameRows.Section.parse((try? String(contentsOf: file, encoding: .utf8)) ?? "").map(\.key))
    }

    /// Every game's entries, installed or not, so a game installed later works from its first start.
    /// Returns what went wrong, by game.
    public static func settleAll(context: DiscoveryContext, games: [UInt32: Game] = bundled) -> [String] {
        games.values.sorted { $0.steamAppID < $1.steamAppID }.compactMap { game in
            do { try RecommendedSettings(game: game, home: context.homeDirectory, runsKosmicKrisp: context.runsKosmicKrisp).settle(); return nil }
            catch { return "\(game.name): \(error.localizedDescription)" }
        }
    }
}
