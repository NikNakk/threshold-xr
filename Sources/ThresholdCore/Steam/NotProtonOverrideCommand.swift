import Foundation

/// The command-line form of Components → Local Build Overrides → Windows · NotProton.
///
/// It reads the saved Windows overrides, applies the requested changes and hands the
/// complete set to `StackActivation.applyLocalBuildOverrides`, the same call the app's
/// Apply Changes and Reapply Windows Builds buttons make. Native overrides are kept as
/// they are, so a Windows-only change never reinstalls the Monado service.
public struct NotProtonOverrideCommand: Sendable {
    public typealias Role = NotProtonComponentStore.Role

    public static let usage = """
        Usage:
          threshold-xr-service notproton list [--json]
          threshold-xr-service notproton roles
          threshold-xr-service notproton set ROLE PATH [ROLE PATH ...] [options]
          threshold-xr-service notproton clear ROLE [ROLE ...] [options]
          threshold-xr-service notproton clear --all [options]
          threshold-xr-service notproton reapply [options]

        set, clear and reapply regenerate the NotProton composition from the saved
        overrides plus these changes and install ~/Library/Application Support/notproton/
        plugins/threshold-xr.conf, as Apply Changes does in the app. NotProton reads the new
        plugin at the next game launch; Steam does not need a restart.

        PATH is a build folder or file, as the app's Choose Build… accepts. For xrizer, pass
        the folder holding bin/vrclient_x64.dll: it also copies bin/vrclient.dll (32-bit).
        A vrclient_x64.dll file override replaces only the 64-bit client.

        Options:
          --dry-run      Show the overrides that would be applied and change nothing.
          --uevr DIR     UEVR folder for a new UEVR injector override (default: the app's saved choice).
          --home DIR     Use DIR instead of your home folder (for testing).
        """

    public enum Action: Equatable, Sendable {
        case list(json: Bool)
        case roles
        /// `clearAll` drops every saved Windows override before `set` is applied.
        case apply(set: [Role: URL], clear: Set<Role>, clearAll: Bool)
    }

    public struct Options: Equatable, Sendable {
        public var dryRun = false
        public var uevr: URL?
        public var home: URL?
        public init() {}
    }

    public struct UsageError: LocalizedError, Equatable {
        public let message: String
        public init(_ message: String) { self.message = message }
        public var errorDescription: String? { message }
    }

    public let action: Action
    public let options: Options

    public init(action: Action, options: Options = Options()) {
        self.action = action
        self.options = options
    }

    // MARK: Parsing

    /// Accepts the role's identifier (`bridge`, `monado-arm64`, `uevr-injector`, …),
    /// case-insensitively, plus a few short forms.
    public static func role(_ name: String) -> Role? {
        let key = name.lowercased().replacingOccurrences(of: "_", with: "-")
        let aliases: [String: Role] = [
            "uevr": .uevr, "wineopenxr": .bridge, "monado-x86_64": .monado, "monado-x64": .monado,
            "kosmickrisp-x86_64": .kosmickrisp, "kk": .kosmickrisp, "kk-arm64": .kosmickrispArm64,
        ]
        return Role(rawValue: key) ?? aliases[key]
    }

    /// `directory` resolves relative paths; `home` expands `~`.
    public static func parse(_ arguments: [String], directory: URL, home: URL) throws -> Self {
        var args = arguments
        var options = Options()
        var positional: [String] = []
        var json = false, all = false
        while !args.isEmpty {
            let arg = args.removeFirst()
            func value() throws -> String {
                guard let next = args.first, !next.hasPrefix("--") else { throw UsageError("\(arg) needs a value.\n\n\(usage)") }
                args.removeFirst()
                return next
            }
            switch arg {
            case "--help", "-h": throw UsageError(usage)
            case "--json": json = true
            case "--all": all = true
            case "--dry-run": options.dryRun = true
            case "--uevr": options.uevr = path(try value(), directory: directory, home: home)
            case "--home": options.home = path(try value(), directory: directory, home: home)
            case "--": positional += args; args.removeAll()
            default:
                guard !arg.hasPrefix("--") else { throw UsageError("Unknown option \(arg).\n\n\(usage)") }
                positional.append(arg)
            }
        }
        guard let verb = positional.first else { throw UsageError(usage) }
        let rest = Array(positional.dropFirst())
        func roles(_ names: [String]) throws -> [Role] {
            try names.map { name in
                guard let role = role(name) else {
                    throw UsageError("Unknown Windows component \(name). Run `threshold-xr-service notproton roles`.")
                }
                return role
            }
        }
        let action: Action
        switch verb {
        case "list", "status":
            guard rest.isEmpty else { throw UsageError(usage) }
            action = .list(json: json)
        case "roles":
            guard rest.isEmpty else { throw UsageError(usage) }
            action = .roles
        case "set":
            guard !rest.isEmpty, rest.count.isMultiple(of: 2) else {
                throw UsageError("set takes ROLE PATH pairs.\n\n\(usage)")
            }
            var set: [Role: URL] = [:]
            for index in stride(from: 0, to: rest.count, by: 2) {
                let role = try roles([rest[index]])[0]
                guard set[role] == nil else { throw UsageError("\(role.rawValue) is given twice.") }
                set[role] = path(rest[index + 1], directory: directory, home: home)
            }
            action = .apply(set: set, clear: [], clearAll: false)
        case "clear", "restore":
            guard all != !rest.isEmpty else { throw UsageError("clear takes ROLE names or --all.\n\n\(usage)") }
            action = .apply(set: [:], clear: Set(try roles(rest)), clearAll: all)
        case "reapply", "apply":
            guard rest.isEmpty else { throw UsageError(usage) }
            action = .apply(set: [:], clear: [], clearAll: false)
        default:
            throw UsageError("Unknown command \(verb).\n\n\(usage)")
        }
        let applies = if case .apply = action { true } else { false }
        if json && action != .list(json: true) { throw UsageError("--json applies only to list.") }
        if all && action != .apply(set: [:], clear: [], clearAll: true) { throw UsageError("--all applies only to clear.") }
        if (options.dryRun || options.uevr != nil) && !applies {
            throw UsageError("--dry-run and --uevr apply only to set, clear and reapply.")
        }
        return Self(action: action, options: options)
    }

    private static func path(_ text: String, directory: URL, home: URL) -> URL {
        let expanded = PathTools.expandTilde(text, home: home)
        return (expanded.hasPrefix("/") ? URL(fileURLWithPath: expanded) : directory.appending(path: expanded))
            .standardizedFileURL
    }

    // MARK: Planning

    /// The complete Windows selection to hand to `applyLocalBuildOverrides`.
    public static func plan(saved: [Role: URL], set: [Role: URL], clear: Set<Role>, clearAll: Bool) throws -> [Role: URL] {
        if let missing = clear.sorted(by: { $0.rawValue < $1.rawValue }).first(where: { saved[$0] == nil && set[$0] == nil }) {
            throw UsageError("\(missing.rawValue) has no Windows override to clear.")
        }
        if let both = clear.first(where: { set[$0] != nil }) {
            throw UsageError("\(both.rawValue) cannot be set and cleared together.")
        }
        var next = clearAll ? [:] : saved
        for role in clear { next[role] = nil }
        next.merge(set) { $1 }
        // As in the app, applying needs either a change or something to rebuild.
        if next.isEmpty && saved.isEmpty {
            throw UsageError("There are no Windows overrides to apply. Use `set ROLE PATH`.")
        }
        return next
    }

    /// Warnings about a path before it is applied: a missing path, or how xrizer picks up its 32-bit client.
    public static func notes(for role: Role, path: URL) -> [String] {
        guard FileProbe.exists(path) else { return ["\(role.rawValue): \(path.path) does not exist."] }
        guard role == .xrizer else { return [] }
        if FileProbe.isDirectory(path) {
            if path.lastPathComponent == "payload" { return [] }
            guard FileProbe.exists(path.appending(path: "bin/vrclient_x64.dll")) else {
                return ["xrizer: \(path.path) has no bin/vrclient_x64.dll. Pass the folder that contains bin/."]
            }
            return FileProbe.exists(path.appending(path: "bin/vrclient.dll"))
                ? ["xrizer: using bin/vrclient_x64.dll and the 32-bit bin/vrclient.dll from this folder."]
                : ["xrizer: this folder has no bin/vrclient.dll, so 32-bit games keep the base plugin's client."]
        }
        if path.lastPathComponent.lowercased() == "vrclient_x64.dll" {
            let folder = path.deletingLastPathComponent().deletingLastPathComponent()
            return ["xrizer: a vrclient_x64.dll file override replaces only the 64-bit client; 32-bit games keep the base plugin's vrclient.dll. To include the 32-bit client, pass \(folder.path) instead."]
        }
        return []
    }

    // MARK: Running

    /// The app keeps its UEVR folder in its own preferences; the helper reads them from there.
    public static let appDefaultsDomain = "com.nickkennedy.threshold-xr"
    public static let uevrDefaultsKey = "NotProtonComposerChoices"

    /// The UEVR folder saved by the app's composer, if it still holds UEVRBackend.dll.
    public static func savedUEVRFolder(_ defaults: UserDefaults?) -> URL? {
        struct Choices: Decodable { var uevr: String? }
        guard let data = defaults?.data(forKey: uevrDefaultsKey),
              let path = (try? JSONDecoder().decode(Choices.self, from: data))?.uevr else { return nil }
        let url = URL(fileURLWithPath: path)
        return FileProbe.exists(url.appending(path: "UEVRBackend.dll")) ? url : nil
    }

    /// Runs the command and returns its exit status. `output` receives standard output, `log` progress.
    public func run(context: DiscoveryContext, activation: StackActivation? = nil,
                    output: @escaping @Sendable (String) -> Void,
                    log: @escaping @Sendable (String) -> Void) async throws -> Int32 {
        if case .roles = action {
            for role in Role.allCases {
                output("\(role.rawValue.padding(toLength: 18, withPad: " ", startingAt: 0)) \(role.title)\n")
            }
            return 0
        }
        let activation = activation ?? StackActivation(context: context)
        guard let current = try activation.localBuildOverrides() else {
            throw UsageError("Activate a native stack in Threshold XR before applying local builds.")
        }
        let saved = current.windows
        switch action {
        case .roles: return 0
        case .list(let json):
            output(Self.describe(saved, json: json, home: context.homeDirectory))
            return 0
        case let .apply(set, clear, clearAll):
            let windows = try Self.plan(saved: saved, set: set, clear: clear, clearAll: clearAll)
            for (role, path) in windows.sorted(by: { $0.key.rawValue < $1.key.rawValue }) {
                for note in Self.notes(for: role, path: path) { log(note + "\n") }
            }
            if let missing = windows.first(where: { !FileProbe.exists($0.value) }) {
                throw UsageError("\(missing.key.rawValue): \(missing.value.path) does not exist.")
            }
            let verb = windows.isEmpty ? "Restoring the base NotProton plugin" :
                (windows == saved ? "Reapplying" : "Applying") + " \(windows.count) Windows override\(windows.count == 1 ? "" : "s")"
            output(verb + (options.dryRun ? " (dry run):\n" : ":\n"))
            output(Self.describe(windows, json: false, home: context.homeDirectory))
            if options.dryRun { return 0 }
            let uevr = options.uevr ?? (options.home == nil
                ? Self.savedUEVRFolder(UserDefaults(suiteName: Self.appDefaultsDomain)) : nil)
            try await activation.applyLocalBuildOverrides(current.paths, windows: windows, uevr: uevr, log: log)
            output("Installed the NotProton plugin. The next game launch uses it.\n")
            return 0
        }
    }

    public static func describe(_ windows: [Role: URL], json: Bool, home: URL) -> String {
        if json {
            let values = Dictionary(uniqueKeysWithValues: windows.map { ($0.key.rawValue, $0.value.path) })
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            return String(decoding: (try? encoder.encode(values)) ?? Data("{}".utf8), as: UTF8.self) + "\n"
        }
        guard !windows.isEmpty else { return "No Windows overrides; the plugin uses the stack's base builds.\n" }
        return windows.sorted(by: { $0.key.rawValue < $1.key.rawValue }).map { role, url in
            let path = url.path.hasPrefix(home.path + "/") ? "~" + url.path.dropFirst(home.path.count) : url.path
            return "  \(role.rawValue.padding(toLength: 18, withPad: " ", startingAt: 0)) \(path)\n"
        }.joined()
    }
}
