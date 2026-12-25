import Foundation

/// The per-game NotProton entries Threshold XR writes, and which of them is on.
///
/// NotProton reads both files each time a game starts, so a change needs neither a Steam restart nor
/// Steam's own settings, which a running Steam overwrites. A game with a VR mod has two entries in
/// `plugins/threshold-xr-games.conf`, one for VR and one for flat; a game with VR of its own has one for
/// each plugin option it needs (`RecommendedSettings`). All are limited to the game's app ID, and those
/// named in `plugin-defaults` are on. NotProton owns that second file, so every line that isn't ours is kept.
struct NotProtonGameRows {
    static let marker = "# Threshold XR per-game defaults"
    /// NotProton refuses an entry with more.
    static let maximumEnvironment = 16

    /// A `[KEY]` block of a NotProton descriptor, with its lines as written.
    struct Section: Equatable {
        var key: String
        var lines: [String]

        func values(_ field: String) -> [String] {
            lines.compactMap { line in
                let parts = line.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
                return parts.count == 2 && parts[0] == field ? parts[1] : nil
            }
        }

        static func parse(_ text: String) -> [Section] {
            var sections: [Section] = []
            for line in text.components(separatedBy: "\n").map({ $0.trimmingCharacters(in: .whitespaces) }) {
                if line.hasPrefix("["), line.hasSuffix("]") {
                    sections.append(Section(key: String(line.dropFirst().dropLast()), lines: []))
                } else if !line.isEmpty, !line.hasPrefix("#"), !sections.isEmpty {
                    sections[sections.count - 1].lines.append(line)
                }
            }
            return sections
        }
    }

    let home: URL
    let support: URL

    init(home: URL) {
        self.home = home
        support = home.appending(path: "Library/Application Support/notproton")
    }

    private var gamesFile: URL { support.appending(path: "plugins/threshold-xr-games.conf") }
    private var defaultsFile: URL { support.appending(path: "plugin-defaults") }

    static func key(_ mode: GamePlayMode, appID: UInt32) -> String {
        "NOTPROTON_TXR_\(mode == .vr ? "GAME" : "FLAT")_\(appID)"
    }

    /// Whether an entry is one of the game's own.
    static func owns(_ entry: String, appID: UInt32) -> Bool {
        GamePlayMode.allCases.contains { entry == key($0, appID: appID) } || entry.hasPrefix(key(.vr, appID: appID) + "_")
    }

    static let pluginKey = "NOTPROTON_THRESHOLD_XR"

    /// The installed Threshold XR plugin's entries.
    var pluginSections: [Section] {
        Section.parse((try? String(contentsOf: support.appending(path: "plugins/threshold-xr.conf"), encoding: .utf8)) ?? "")
    }

    /// The plugin's main entry, whose files and runtime the VR entries share.
    var pluginSection: Section? { pluginSections.first { $0.key == Self.pluginKey } }

    /// The defaults arrived in NotProton 1.3.2, but choosing the runner's files for a default limited to one
    /// game needs a later fix: the run script must know the app ID before it picks them.
    var notProtonProblem: String? {
        let steam = home.appending(path: "Library/Application Support/Steam/compatibilitytools.d")
        let scripts = tools.compactMap { try? String(contentsOf: steam.appending(path: "\($0)/run"), encoding: .utf8) }
        guard !scripts.isEmpty else { return "Install NotProton and follow its own setup first." }
        let ready = scripts.allSatisfy { script in
            guard script.contains("np_feat_defaults_read"), let appID = script.range(of: "\napp_id=\"$STEAM_COMPAT_APP_ID\""),
                  let pick = script.range(of: "|| np_feat_pick_variants") else { return false }
            return appID.lowerBound < pick.lowerBound
        }
        return ready ? nil : "This version of NotProton can't use settings for one game. Update NotProton."
    }

    /// The compatibility tools NotProton added to Steam.
    var tools: [String] {
        let text = (try? String(contentsOf: support.appending(path: "tools"), encoding: .utf8)) ?? ""
        return text.split(separator: "\n").compactMap { $0.split(separator: "\t").first.map(String.init) }
    }

    /// The OpenXR loader the installed plugin gives Windows games.
    var openXRLoader: URL? {
        guard let stage = pluginSection?.values("stage").first else { return nil }
        let loader = URL(fileURLWithPath: stage).appending(path: "openxr_loader.dll")
        return FileProbe.exists(loader) ? loader : nil
    }

    /// `playerOptions` are the variables the player set in the game's Steam launch options. NotProton would
    /// let an entry override them, so they are left out here and the player's own choice applies.
    static func sections(for recipe: GameRecipe, plugin: Section?, foveation: Bool, loadsMod: Bool,
                         playerOptions: Set<String>) throws -> [Section] {
        func env(_ mode: GameRecipe.Mode, foveation: Bool) -> [String] {
            var values = mode.env
            if foveation { values.merge(mode.foveationEnv ?? [:]) { mode, _ in mode } }
            if !loadsMod { values["THRESHOLD_XR_MODE"] = nil }
            return values.filter { !playerOptions.contains($0.key) || $0.key == "THRESHOLD_XR_MODE" }
                .sorted { $0.key < $1.key }.map { "env = \($0.key)=\($0.value)" }
        }
        func section(_ mode: GamePlayMode, label: String, description: String, _ body: [String]) throws -> Section {
            let overrides = loadsMod ? recipe.mod.dllOverrides.map { ["overrides = \($0)"] } ?? [] : []
            let section = Section(key: key(mode, appID: recipe.steamAppID), lines: [
                "label = Threshold XR for \(recipe.name) (\(label))", "description = \(description)",
                "section = dev", "apps = \(recipe.steamAppID)",
            ] + overrides + body)
            guard section.values("env").count <= maximumEnvironment else {
                throw ReleaseError.invalid("The recipe for \(recipe.name) has more settings than NotProton accepts.")
            }
            return section
        }
        let tools = plugin?.values("tools").map { "tools = \($0)" } ?? []
        let flat = try section(.flat, label: "flat", description: "Plays on the desktop with the graphics Threshold XR tested.",
                               tools + env(recipe.flat, foveation: false))
        guard let plugin, loadsMod else { return [flat] }
        let shared = ["variants", "requires", "stage", "prelaunch", "env"].flatMap { field in
            plugin.values(field).map { "\(field) = \($0)" }
        }
        let vr = try section(.vr, label: "VR", description: "Plays in the headset with \(recipe.mod.name) and the settings Threshold XR tested.",
                             shared + tools + env(recipe.vr, foveation: foveation))
        return [flat, vr]
    }

    /// Every game shares these files, and several can be updated at once.
    static let lock = NSRecursiveLock()

    /// Replaces one game's entries, keeping the other games'. No sections removes them.
    func write(_ sections: [Section], appID: UInt32) throws {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        let existing = try read(gamesFile)
        let current = Section.parse(existing ?? "")
        if sections.isEmpty, !current.contains(where: { Self.owns($0.key, appID: appID) }) { return }
        if let existing, !existing.hasPrefix(Self.marker) {
            throw ReleaseError.invalid("NotProton's per-game entries are managed outside Threshold XR: \(gamesFile.path)")
        }
        let all = current.filter { !Self.owns($0.key, appID: appID) } + sections
        guard !all.isEmpty else {
            if existing != nil { try FileManager.default.removeItem(at: gamesFile) }
            return
        }
        let text = "\(Self.marker). Written by Threshold XR; change them there.\n" + all.map { section in
            "\n[\(section.key)]\n" + section.lines.map { $0 + "\n" }.joined()
        }.joined()
        guard text.split(separator: "\n").allSatisfy({ $0.utf8.count < 2048 }) else {
            throw ReleaseError.invalid("A per-game entry exceeds NotProton's line length limit.")
        }
        if text != existing { try save(text, to: gamesFile) }
    }

    /// Turns on one of a game's entries, or neither.
    func setDefault(_ mode: GamePlayMode?, appID: UInt32) throws {
        try setDefaults(mode.map { [Self.key($0, appID: appID)] } ?? [], appID: appID)
    }

    /// Turns on these of a game's entries and turns off its others.
    func setDefaults(_ keys: [String], appID: UInt32) throws {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        let existing = try read(defaultsFile)
        let old = (existing ?? "").components(separatedBy: "\n").filter { !$0.isEmpty }
        let lines = old.filter { !$0.hasPrefix("windows ") || !Self.owns(String($0.dropFirst(8)), appID: appID) } + keys.map { "windows " + $0 }
        if lines == old { return }
        guard !lines.isEmpty else {
            if existing != nil { try FileManager.default.removeItem(at: defaultsFile) }
            return
        }
        let text = lines.map { $0 + "\n" }.joined()
        if text != existing { try save(text, to: defaultsFile) }
    }

    func currentDefault(appID: UInt32) -> GamePlayMode? {
        let lines = Set(((try? read(defaultsFile)) ?? nil ?? "").components(separatedBy: "\n"))
        return GamePlayMode.allCases.first { lines.contains("windows " + Self.key($0, appID: appID)) }
    }

    private func read(_ file: URL) throws -> String? {
        guard FileProbe.symlinkDestination(file) == nil else {
            throw ReleaseError.invalid("A NotProton settings file is a symbolic link: \(file.path)")
        }
        return FileProbe.exists(file) ? try String(contentsOf: file, encoding: .utf8) : nil
    }

    private func save(_ text: String, to file: URL) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file, options: .atomic)
    }
}
