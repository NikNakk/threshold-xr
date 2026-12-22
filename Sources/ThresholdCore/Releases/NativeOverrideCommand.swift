import Foundation
import MachO

/// The command-line form of Components → Local Build Overrides for the native stack:
/// the Monado service, the KosmicKrisp driver it runs on, and the native clients and hosts.
///
/// Like `NotProtonOverrideCommand`, it reads the saved overrides, applies the requested
/// changes and hands the complete set to `StackActivation.applyLocalBuildOverrides`, the
/// call the app's Apply Changes button makes. Changing Monado or KosmicKrisp reinstalls the
/// Monado service, as the app does.
public struct NativeOverrideCommand: Sendable {
    public typealias Role = LocalBuildOverrides.Component
    public typealias WindowsRole = NotProtonComponentStore.Role

    public static let usage = """
        Usage:
          threshold-xr-service native list [--json]
          threshold-xr-service native roles
          threshold-xr-service native replace [ROLE PATH ...] [--windows ROLE PATH ...] [--dry-run]

        replace replaces BOTH override lists, clearing every omitted role.
          threshold-xr-service native set ROLE PATH [ROLE PATH ...] [options]
          threshold-xr-service native clear ROLE [ROLE ...] [options]
          threshold-xr-service native clear --all [options]

        set and clear change the native local build overrides, as Apply Changes does in the
        app. Changing monado or kosmickrisp reinstalls and restarts the Monado service, which
        ends running XR sessions; other roles take effect when an app next starts.

        PATH is what the app's Choose… accepts: for monado, the install prefix holding
        bin/monado-service and share/openxr/1/openxr_monado.json; for kosmickrisp, the ICD
        JSON the service's VK_DRIVER_FILES should name; see `native roles` for the rest.

        Windows games' Monado clients must match the service. When the service changes,
        the saved Windows overrides are reapplied; pass matching clients with --windows, as in
          native set monado DIR/macos-arm64 --windows monado DIR/macos-x86_64 --windows monado-arm64 DIR/macos-arm64

        Options:
          --windows ROLE PATH  Also set a Windows override (see `notproton roles`); repeatable.
          --dry-run            Show what would be applied and change nothing.
          --uevr DIR           UEVR folder for a new UEVR injector override (default: the app's saved choice).
          --home DIR           Use DIR instead of your home folder (for testing).
        """

    public enum Action: Equatable, Sendable {
        case list(json: Bool)
        case roles
        /// `clearAll` drops every saved native override before `set` is applied.
        case apply(set: [Role: URL], clear: Set<Role>, clearAll: Bool)
    }

    private static let nothingToChange = "Nothing to change: the native overrides are already set this way."

    public struct Options: Equatable, Sendable {
        public var replaceBoth = false
        public var dryRun = false
        public var windows: [WindowsRole: URL] = [:]
        public var uevr: URL?
        public var home: URL?
        public init() {}
    }

    public typealias UsageError = NotProtonOverrideCommand.UsageError

    public let action: Action
    public let options: Options

    public init(action: Action, options: Options = Options()) {
        self.action = action
        self.options = options
    }

    // MARK: Parsing

    /// The name the command shows for a role: `monado`, `quest-host`, `openxr-loader`, …
    public static func name(_ role: Role) -> String {
        role.rawValue.reduce(into: "") { name, character in
            if character.isUppercase { name += "-" + character.lowercased() } else { name.append(character) }
        }.replacingOccurrences(of: "open-x-r", with: "openxr")
    }

    /// Accepts the shown name, the stored identifier (`questHost`), case-insensitively, plus a few short forms.
    public static func role(_ text: String) -> Role? {
        let key = text.lowercased().replacingOccurrences(of: "_", with: "-")
        let aliases: [String: Role] = ["kk": .kosmickrisp, "monado-service": .monado, "service": .monado,
                                       "openxr": .openXRLoader, "vulkan": .vulkanLoader]
        return Role.allCases.first { name($0) == key || $0.rawValue.lowercased() == key } ?? aliases[key]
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
            case "--windows":
                let name = try value()
                guard let role = NotProtonOverrideCommand.role(name) else {
                    throw UsageError("Unknown Windows component \(name). Run `threshold-xr-service notproton roles`.")
                }
                guard options.windows[role] == nil else { throw UsageError("--windows \(role.rawValue) is given twice.") }
                options.windows[role] = path(try value(), directory: directory, home: home)
            case "--": positional += args; args.removeAll()
            default:
                guard !arg.hasPrefix("--") else { throw UsageError("Unknown option \(arg).\n\n\(usage)") }
                positional.append(arg)
            }
        }
        guard let verb = positional.first else { throw UsageError(usage) }
        let rest = Array(positional.dropFirst())
        func roles(_ names: [String]) throws -> [Role] {
            try names.map { text in
                guard let role = role(text) else {
                    throw UsageError("Unknown native component \(text). Run `threshold-xr-service native roles`.")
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
        case "set", "replace":
            options.replaceBoth = verb == "replace"
            guard rest.count.isMultiple(of: 2), options.replaceBoth || !rest.isEmpty || !options.windows.isEmpty else {
                throw UsageError("set takes ROLE PATH pairs.\n\n\(usage)")
            }
            var set: [Role: URL] = [:]
            for index in stride(from: 0, to: rest.count, by: 2) {
                let role = try roles([rest[index]])[0]
                guard set[role] == nil else { throw UsageError("\(name(role)) is given twice.") }
                set[role] = path(rest[index + 1], directory: directory, home: home)
            }
            action = .apply(set: set, clear: [], clearAll: options.replaceBoth)
        case "clear", "restore":
            guard all != !rest.isEmpty else { throw UsageError("clear takes ROLE names or --all.\n\n\(usage)") }
            action = .apply(set: [:], clear: Set(try roles(rest)), clearAll: all)
        default:
            throw UsageError("Unknown command \(verb).\n\n\(usage)")
        }
        let applies = if case .apply = action { true } else { false }
        if json && action != .list(json: true) { throw UsageError("--json applies only to list.") }
        if all && action != .apply(set: [:], clear: [], clearAll: true) { throw UsageError("--all applies only to clear.") }
        if (options.dryRun || options.uevr != nil || !options.windows.isEmpty) && !applies {
            throw UsageError("--dry-run, --windows and --uevr apply only to set and clear.")
        }
        return Self(action: action, options: options)
    }

    private static func path(_ text: String, directory: URL, home: URL) -> URL {
        let expanded = PathTools.expandTilde(text, home: home)
        return (expanded.hasPrefix("/") ? URL(fileURLWithPath: expanded) : directory.appending(path: expanded))
            .standardizedFileURL
    }

    // MARK: Planning

    public struct Plan: Equatable, Sendable {
        public var native: [Role: URL]
        /// nil leaves the NotProton plugin as it is.
        public var windows: [WindowsRole: URL]?
        public var changesService: Bool
    }

    /// The complete selection to hand to `applyLocalBuildOverrides`. As in the app, a service
    /// change reapplies the saved Windows overrides so the plugin is checked against it.
    public static func plan(saved: [Role: URL], savedWindows: [WindowsRole: URL], set: [Role: URL], clear: Set<Role>,
                            clearAll: Bool, windows: [WindowsRole: URL], replaceBoth: Bool = false) throws -> Plan {
        if let missing = clear.sorted(by: { $0.rawValue < $1.rawValue }).first(where: { saved[$0] == nil && set[$0] == nil }) {
            throw UsageError("\(name(missing)) has no native override to clear.")
        }
        if let both = clear.first(where: { set[$0] != nil }) {
            throw UsageError("\(name(both)) cannot be set and cleared together.")
        }
        var next = clearAll ? [:] : saved
        for role in clear { next[role] = nil }
        next.merge(set) { $1 }
        let changesService = next[.monado] != saved[.monado] || next[.kosmickrisp] != saved[.kosmickrisp]
        var nextWindows: [WindowsRole: URL]?
        if replaceBoth {
            nextWindows = windows.isEmpty && savedWindows.isEmpty ? nil : windows
        } else if !windows.isEmpty {
            nextWindows = savedWindows.merging(windows) { $1 }
        } else if changesService && !savedWindows.isEmpty {
            nextWindows = savedWindows
        }
        if next == saved && nextWindows.map({ $0 == savedWindows }) ?? true {
            throw UsageError(nothingToChange)
        }
        return Plan(native: next, windows: nextWindows, changesService: changesService)
    }

    /// Warnings about a path before it is applied.
    public static func notes(for role: Role, path: URL) -> [String] {
        guard FileProbe.exists(path) else { return ["\(name(role)): \(path.path) does not exist."] }
        switch role {
        case .monado:
            let service = path.appending(path: "bin/monado-service")
            guard FileProbe.isExecutableFile(service),
                  FileProbe.exists(path.appending(path: "share/openxr/1/openxr_monado.json")) else {
                return ["monado: \(path.path) is not a Monado install prefix (bin/monado-service and share/openxr/1/openxr_monado.json)."]
            }
            guard let tag = try? MonadoInstallation.embeddedBuildTag(binary: service, cpu: CPU_TYPE_ARM64, role: "Monado service") else {
                return ["monado: \(service.path) carries no Monado build tag."]
            }
            return ["monado: service build \(tag)."]
        case .kosmickrisp:
            return StackActivation.usableVulkanICD(path.path) ? [] :
                ["kosmickrisp: \(path.path) is not a Vulkan ICD JSON whose library exists."]
        default:
            return []
        }
    }

    /// The Monado build tag of a Windows client override, for comparing with the service.
    static func clientTag(_ role: WindowsRole, path: URL) -> String? {
        let arm64 = role == .monadoArm64
        guard role == .monado || arm64 else { return nil }
        let library = path.pathExtension == "dylib" ? path : path.appending(path: "lib/libopenxr_monado.dylib")
        guard FileProbe.exists(library) else { return nil }
        return try? MonadoInstallation.embeddedBuildTag(binary: library, cpu: arm64 ? CPU_TYPE_ARM64 : CPU_TYPE_X86_64,
                                                        role: arm64 ? "arm64 Monado client" : "x86_64 Monado client")
    }

    // MARK: Running

    /// Runs the command and returns its exit status. `output` receives standard output, `log` progress.
    public func run(context: DiscoveryContext, activation: StackActivation? = nil,
                    output: @escaping @Sendable (String) -> Void,
                    log: @escaping @Sendable (String) -> Void) async throws -> Int32 {
        if case .roles = action {
            for role in Role.allCases {
                output("\(Self.name(role).padding(toLength: 18, withPad: " ", startingAt: 0)) \(role.title): \(role.prompt)\n")
            }
            return 0
        }
        let activation = activation ?? StackActivation(context: context)
        guard let current = try activation.localBuildOverrides() else {
            throw UsageError("Activate a native stack in Threshold XR before applying local builds.")
        }
        switch action {
        case .roles: return 0
        case .list(let json):
            output(Self.describe(current.paths, json: json, home: context.homeDirectory))
            return 0
        case let .apply(set, clear, clearAll):
            let plan: Plan
            do {
                plan = try Self.plan(saved: current.paths, savedWindows: current.windows, set: set, clear: clear,
                                     clearAll: clearAll, windows: options.windows, replaceBoth: options.replaceBoth)
            } catch let error as UsageError where error.message == Self.nothingToChange && !options.dryRun {
                // Repeating a command still repairs a registration that was left behind.
                guard Self.syncSystemRuntime(context: context, output: output, log: log) else { throw error }
                return 0
            }
            for (role, path) in plan.native.sorted(by: { $0.key.rawValue < $1.key.rawValue }) where set[role] != nil {
                for note in Self.notes(for: role, path: path) { log(note + "\n") }
            }
            if let missing = plan.native.first(where: { !FileProbe.exists($0.value) }) {
                throw UsageError("\(Self.name(missing.key)): \(missing.value.path) does not exist.")
            }
            if let missing = plan.windows?.first(where: { !FileProbe.exists($0.value) }) {
                throw UsageError("\(missing.key.rawValue): \(missing.value.path) does not exist.")
            }
            output((plan.native.isEmpty ? "Restoring the stack's native builds" :
                "Applying \(plan.native.count) native override\(plan.native.count == 1 ? "" : "s")") +
                (options.dryRun ? " (dry run):\n" : ":\n"))
            output(Self.describe(plan.native, json: false, home: context.homeDirectory))
            if let windows = plan.windows {
                output("Windows overrides\(options.replaceBoth ? ", replacing all" : options.windows.isEmpty ? ", reapplied" : ""):\n")
                output(NotProtonOverrideCommand.describe(windows, json: false, home: context.homeDirectory))
            }
            if plan.changesService {
                output("This reinstalls and restarts the Monado service.\n")
                let tag = plan.native[.monado].flatMap {
                    try? MonadoInstallation.embeddedBuildTag(binary: $0.appending(path: "bin/monado-service"),
                                                            cpu: CPU_TYPE_ARM64, role: "Monado service")
                }
                if let tag, let windows = plan.windows {
                    for role in [WindowsRole.monado, .monadoArm64] {
                        guard let path = windows[role] else {
                            log("\(role.rawValue): no Windows override; the NotProton plugin's client must also be \(tag).\n")
                            continue
                        }
                        if let client = Self.clientTag(role, path: path), client != tag {
                            log("\(role.rawValue): client \(client) does not match service \(tag); applying will fail.\n")
                        }
                    }
                } else if tag != nil, current.windows.isEmpty {
                    log("Windows games keep the NotProton plugin's Monado clients; they must match the new service.\n")
                }
            }
            if options.dryRun { return 0 }
            let uevr = plan.windows == nil ? nil : options.uevr ?? (options.home == nil
                ? NotProtonOverrideCommand.savedUEVRFolder(UserDefaults(suiteName: NotProtonOverrideCommand.appDefaultsDomain)) : nil)
            try await activation.applyLocalBuildOverrides(plan.native, windows: plan.windows, uevr: uevr, log: log)
            output(plan.windows == nil ? "Native choices applied. Relaunch affected apps.\n" :
                "Choices applied. The next Windows game launch uses the updated NotProton plugin.\n")
            Self.syncSystemRuntime(context: context, output: output, log: log)
            return 0
        }
    }

    /// Points a registered system OpenXR runtime at the service's own client, as the app does when
    /// it refreshes. Returns whether it changed. A failure doesn't undo the applied builds.
    @discardableResult
    private static func syncSystemRuntime(context: DiscoveryContext, output: (String) -> Void,
                                          log: (String) -> Void) -> Bool {
        do {
            let runtime = MonadoInstallation.discover(context: context).runtimeManifest
            guard try SystemRuntimeRegistration.sync(runtime, context: context) else { return false }
            output("Applications outside Threshold XR now use the same Monado.\n")
            return true
        } catch {
            log("Could not update the system OpenXR runtime: \(error.localizedDescription)\n")
            return false
        }
    }

    public static func describe(_ paths: [Role: URL], json: Bool, home: URL) -> String {
        if json {
            let values = Dictionary(uniqueKeysWithValues: paths.map { (name($0.key), $0.value.path) })
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            return String(decoding: (try? encoder.encode(values)) ?? Data("{}".utf8), as: UTF8.self) + "\n"
        }
        guard !paths.isEmpty else { return "No native overrides; the stack's own builds are in use.\n" }
        return paths.sorted(by: { name($0.key) < name($1.key) }).map { role, url in
            let path = url.path.hasPrefix(home.path + "/") ? "~" + url.path.dropFirst(home.path.count) : url.path
            return "  \(name(role).padding(toLength: 18, withPad: " ", startingAt: 0)) \(path)\n"
        }.joined()
    }
}
