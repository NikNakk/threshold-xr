import Foundation

/// Every application Threshold XR and Threshold Home can start, from four
/// sources: Threshold Home's catalog (`apps.json`), the applications
/// threshold-runtime provides (`threshold-run --list --json`), the Mac games
/// the native games package knows, and the VR games macOS Steam has installed. Both apps load this one list, so an app
/// added to any source appears in both.
public struct ApplicationCatalog: Sendable, Equatable {
    public enum Source: String, Sendable, Hashable, CaseIterable {
        case shellCatalog
        case framework
        case native
        case steam

        /// The heading both apps show for this source's applications.
        public var title: String {
            switch self {
            case .shellCatalog: return "Manually configured"
            case .framework: return "Threshold Runtime"
            case .native: return "Mac games"
            case .steam: return "Steam"
            }
        }
    }

    /// The applications from one source, in list order.
    public func targets(from source: Source) -> [LaunchTarget] {
        targets.filter { $0.source == source }
    }

    /// A source whose applications could only be read partially or are unavailable.
    public struct Problem: Sendable, Equatable {
        public var source: Source
        public var message: String
    }

    public var targets: [LaunchTarget]
    public var problems: [Problem]

    public init(targets: [LaunchTarget] = [], problems: [Problem] = []) {
        self.targets = targets
        self.problems = problems
    }

    public func problem(_ source: Source) -> String? {
        problems.first { $0.source == source }?.message
    }

    /// Reads the application sources off the main thread.
    public static func load(context: DiscoveryContext) -> ApplicationCatalog {
        merge(
            shell: Result { try ShellAppCatalog.load(context: context) },
            framework: Result { try FrameworkCatalog.load(context: context) },
            native: Result {
                guard let package = try NativeXRPackage.locate(context: context) else { return [] }
                return try NativeGame.installed(package, context: context)
            },
            steam: Result { try SteamLibrary.scan(context: context) },
            context: context
        )
    }

    /// Catalog entries first, then framework applications, then Steam games. An
    /// earlier source keeps its place if an id clashes (framework and Steam ids
    /// are prefixed, so only a deliberate `threshold-runtime.<id>` or
    /// `steam.<appid>` entry can clash).
    static func merge(
        shell: Result<[ShellAppEntry], Error>,
        framework: Result<[FrameworkProfile], Error>,
        native: Result<[NativeGame], Error> = .success([]),
        steam: Result<SteamLibrary.Scan, Error> = .success(.init()),
        context: DiscoveryContext
    ) -> ApplicationCatalog {
        var catalog = ApplicationCatalog()
        switch shell {
        case let .success(entries):
            catalog.targets += entries.map { LaunchTarget(entry: $0, context: context) }
        case let .failure(error):
            catalog.problems.append(Problem(source: .shellCatalog, message: error.localizedDescription))
        }
        switch framework {
        case let .success(profiles):
            let runner = FrameworkCatalog.runner(context: context)
            let taken = Set(catalog.targets.map(\.id))
            catalog.targets += profiles.map { profile in
                var target = LaunchTarget(profile: profile, runner: runner)
                target.environment["THRESHOLD_PROFILES"] = ApplicationEditing.profileDirectory(context: context).path
                target.environment["THRESHOLD_PACKAGE_MANAGER"] = context.environment["THRESHOLD_PACKAGE_MANAGER"] ?? LocalPackageManager.bundledHelper.path
                let selected = context.environment["THRESHOLD_LAUNCH_STACK"].map(context.expand)
                    ?? LaunchStack.selectedURL(home: context.homeDirectory)
                if context.environment["THRESHOLD_LAUNCH_STACK"] != nil || FileProbe.exists(selected) {
                    target.environment["THRESHOLD_LAUNCH_STACK"] = selected.path
                }
                return target
            }.filter { !taken.contains($0.id) }
        case let .failure(error):
            catalog.problems.append(Problem(source: .framework, message: error.localizedDescription))
        }
        switch native {
        case let .success(games):
            let taken = Set(catalog.targets.map(\.id))
            catalog.targets += games.map { $0.target(context: context) }.filter { !taken.contains($0.id) }
        case let .failure(error):
            catalog.problems.append(Problem(source: .native, message: error.localizedDescription))
        }
        switch steam {
        case let .success(scan):
            let taken = Set(catalog.targets.map(\.id))
            catalog.targets += scan.games.map(LaunchTarget.init(steamGame:)).filter { !taken.contains($0.id) }
            if let warning = scan.warning {
                catalog.problems.append(Problem(source: .steam, message: warning))
            }
        case let .failure(error):
            catalog.problems.append(Problem(source: .steam, message: "macOS Steam's library could not be read: \(error.localizedDescription)"))
        }
        return catalog
    }
}
