import Foundation

/// An application Threshold XR or Threshold Home can start (see `ApplicationCatalog`).
public struct LaunchTarget: Sendable, Hashable, Identifiable {
    public enum Kind: String, Sendable, Hashable {
        /// A macOS application bundle, opened through Launch Services.
        case appBundle
        /// An executable or script, run as a child process with its output logged.
        case executable
        /// An application the guest-app framework provides, started through threshold-run.
        case frameworkProfile
        /// A game installed in macOS Steam, started by the running Steam client (`url` is a `steam://` URL).
        case steamGame
        /// A Mac game opened with the native games package (`NativeXRPackage`) loaded into it.
        case nativeGame
    }

    public var id: String
    public var title: String
    public var subtitle: String?
    public var systemImage: String?
    public var url: URL
    public var kind: Kind
    public var arguments: [String]
    /// Overrides applied on top of the login-session environment.
    public var environment: [String: String]
    /// The OpenXR application name the app reports, used to recognise its
    /// Monado client.
    public var openXRApplicationName: String?
    /// The framework profile this target starts (kind `.frameworkProfile`).
    public var frameworkProfileID: String?
    /// The profile file path recorded when this target was listed, so a shadowed
    /// profile file under the same ID cannot launch silently.
    public var frameworkProfilePath: String?
    public var guestDependencies: GuestDependencyResolution?
    /// Reasons the target cannot start, known before launch (missing components).
    public var unavailableReasons: [String] = []
    /// The executable macOS names in crash reports, when it is not the target's own.
    public var hostProcessName: String?
    /// How long its OpenXR client may take to appear, when longer than a launcher's default.
    public var clientTimeout: TimeInterval?
    /// How long Stop waits after the first request before forcing it, when
    /// longer than a launcher's default.
    public var stopGracePeriod: TimeInterval?
    /// The Steam game this target starts (kind `.steamGame`).
    public var steamAppID: UInt32?
    public var steamInstallFolder: URL?
    /// The VR mod a Steam game runs with, when Steam does not list it as VR.
    public var steamVRMod: SteamVRMod?
    /// How to set up and start a game Threshold XR has a VR mod recipe for (kind `.steamGame`).
    public var gameSetup: GameSetup?
    /// The settings Threshold XR recommends for a game with VR of its own (kind `.steamGame`).
    public var recommendedSettings: RecommendedSettings?
    /// How Threshold XR sets up the game's Linux or Android version (kind `.steamGame`).
    public var steamVersion: SteamVersionSetup?
    /// How a game with a recipe starts; VR unless the player asks for flat.
    public var playMode = GamePlayMode.vr
    /// The game this target starts (kind `.nativeGame`).
    public var nativeGame: NativeGame?

    public init(
        id: String,
        title: String,
        subtitle: String? = nil,
        systemImage: String? = nil,
        url: URL,
        kind: Kind? = nil,
        arguments: [String] = [],
        environment: [String: String] = [:],
        openXRApplicationName: String? = nil
    ) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.systemImage = systemImage
        self.url = url
        self.kind = kind ?? (url.pathExtension == "app" ? .appBundle : .executable)
        self.arguments = arguments
        self.environment = environment
        self.openXRApplicationName = openXRApplicationName
    }

    /// Update just the launch paths without running the framework catalog.
    public func refreshingLaunchDependencies(context: DiscoveryContext) -> LaunchTarget {
        if let nativeGame { return nativeGame.target(context: context) }
        guard kind == .frameworkProfile else { return self }
        var target = self
        let configuration = FrameworkConfiguration(context: context)
        target.url = configuration.runner
        target.environment = configuration.applying(to: environment)
        target.guestDependencies = nil
        return target
    }

    /// Re-read the current profile before preflight. A stack change can replace
    /// the host executable and repair (or introduce) missing components.
    public func resolvedForLaunch(context: DiscoveryContext) async throws -> LaunchTarget {
        guard nativeGame != nil || kind == .frameworkProfile else { return self }
        return try await Task.detached(priority: .userInitiated) {
            if let nativeGame { return nativeGame.target(context: context) }
            let configuration = FrameworkConfiguration(context: context)
            let profiles = try FrameworkCatalog.load(context: context, configuration: configuration)
            guard let profile = profiles.first(where: { $0.id == frameworkProfileID }) else {
                throw FrameworkCatalogError.listFailed("The selected profile for \(title) is no longer available.")
            }
            if let expectedPath = frameworkProfilePath {
                let expected = FileProbe.resolved(URL(fileURLWithPath: expectedPath)).path
                let actual = FileProbe.resolved(URL(fileURLWithPath: profile.path)).path
                guard expected == actual else {
                    throw FrameworkCatalogError.listFailed("The selected profile for \(title) changed files (\(profile.path)). Refresh Applications and try again.")
                }
            }
            guard configuration == FrameworkConfiguration(context: context) else {
                throw FrameworkCatalogError.listFailed("The runtime changed during preparation. Try launching again.")
            }
            var target = configuration.target(profile)
            target.arguments = arguments
            target.environment = configuration.applying(to: environment)
            return target
        }.value
    }

    /// A target for an entry in Threshold Home's catalog, so both use one list.
    public init(entry: ShellAppEntry, context: DiscoveryContext) {
        self.init(
            id: entry.id,
            title: entry.title,
            subtitle: entry.subtitle,
            systemImage: entry.systemImage,
            url: context.expand(entry.path),
            arguments: entry.arguments ?? [],
            environment: entry.environment ?? [:],
            openXRApplicationName: entry.openXRApplicationName
        )
    }

    /// A target for a framework application: threshold-run with the profile's id.
    public init(profile: FrameworkProfile, runner: URL) {
        self.init(
            id: "threshold-runtime.\(profile.id)",
            title: profile.title,
            subtitle: profile.subtitle,
            systemImage: profile.systemImage,
            url: runner,
            kind: .frameworkProfile,
            arguments: [profile.id],
            openXRApplicationName: profile.openXRApplicationName
        )
        frameworkProfileID = profile.id
        frameworkProfilePath = profile.path
        guestDependencies = profile.dependencyResolution
        unavailableReasons = profile.missingComponents.map { "missing \($0)" }
        hostProcessName = profile.hostProcessName
        // Guest hosts load a whole game before connecting to Monado.
        clientTimeout = 120
        // threshold-run stops the app itself (SIGTERM, then SIGKILL after 5 s)
        // and restores its files; forcing threshold-run sooner would orphan the app.
        stopGracePeriod = 10
    }

    /// A target for a VR game macOS Steam has installed, started through Steam.
    public init(steamGame game: SteamGame) {
        self.init(
            id: "steam.\(game.appID)",
            title: game.name,
            subtitle: "Steam",
            systemImage: "gamecontroller.fill",
            url: SteamLauncher.url(for: game),
            kind: .steamGame,
            openXRApplicationName: game.name
        )
        steamAppID = game.appID
        steamInstallFolder = game.isInstalled ? game.installFolder : nil
        steamVRMod = game.vrMod
        gameSetup = game.setup
        recommendedSettings = game.recommended
        if let setup = game.setup, (try? setup.status())?.isInstalled != true {
            unavailableReasons = ["set up its VR mod in Threshold XR first"]
        }
        if game.recommended?.needsNewerMacOS == true { unavailableReasons = [MacGraphics.requirement] }
        steamVersion = game.steamVersion
        if let version = game.steamVersion {
            openXRApplicationName = version.game.openXRName
            hostProcessName = version.game.platform.hostName
            if let problem = version.status().problem { unavailableReasons = [problem] }
        }
        if let mac = game.setup?.recipe.macCopy {
            openXRApplicationName = mac.openXRName
            hostProcessName = game.setup?.recipe.executable
        }
        // Wine and the game's first-run setup can come before its OpenXR client.
        clientTimeout = 180
        // The rig's runner closes the game and its Wine server on SIGTERM.
        stopGracePeriod = 20
    }

    /// Which part of the application list this target comes from.
    public var source: ApplicationCatalog.Source {
        switch kind {
        case .frameworkProfile: return .framework
        case .steamGame: return .steam
        case .nativeGame: return .native
        case .appBundle, .executable: return .shellCatalog
        }
    }

    /// The executable name macOS uses in crash reports.
    public var processName: String {
        if let hostProcessName { return hostProcessName }
        if kind == .appBundle || kind == .nativeGame,
           let info = FileProbe.readPlist(url.appending(path: "Contents/Info.plist")),
           let executable = info["CFBundleExecutable"] as? String {
            return executable
        }
        return url.deletingPathExtension().lastPathComponent
    }

    /// Names that may identify this app's Monado client.
    public var clientNameCandidates: [String] {
        [openXRApplicationName, title, processName].compactMap { $0?.lowercased() }
    }
}

/// A problem found before launching.
public struct LaunchIssue: Sendable, Equatable, Hashable {
    public enum Severity: Sendable, Equatable, Hashable {
        /// The launch cannot go ahead.
        case blocking
        /// The app may start but probably will not reach the headset.
        case warning
        /// Worth knowing; nothing is wrong.
        case info
    }

    public var severity: Severity
    public var message: String

    public init(_ severity: Severity, _ message: String) {
        self.severity = severity
        self.message = message
    }
}

/// Checks a target against the current runtime state.
public enum LaunchPreflight {
    public static func check(_ target: LaunchTarget, monado: MonadoStatus?, alreadyRunning: Bool) -> [LaunchIssue] {
        var issues: [LaunchIssue] = []
        let path = target.url.path

        if alreadyRunning {
            issues.append(.init(.blocking, "\(target.title) is already running from Threshold XR."))
        }
        switch target.kind {
        case .appBundle:
            if !FileProbe.isDirectory(target.url) {
                issues.append(.init(.blocking, "The application was not found at \(path)."))
            }
        case .steamGame:
            if let folder = target.steamInstallFolder, !FileProbe.isDirectory(folder) {
                issues.append(.init(.blocking, "\(target.title) is no longer installed in Steam."))
            }
            if !ProcessTable.isRunning(named: SteamLauncher.clientProcessName) {
                issues.append(.init(.blocking, SteamLauncher.notRunningMessage))
            }
        case .nativeGame:
            if !FileProbe.isDirectory(target.url) {
                issues.append(.init(.blocking, "\(target.title) is no longer installed in Steam."))
            }
            if target.nativeGame?.isListedBySteam == false {
                issues.append(.init(.info, "Steam does not list \(target.title) as installed, though its files are there. Installing it again in Steam, in the same library, repairs that."))
            }
            if !ProcessTable.isRunning(named: SteamLauncher.clientProcessName) {
                issues.append(.init(.blocking, "Start Steam and try again."))
            }
            if !alreadyRunning, ProcessTable.isRunning(named: target.processName) {
                issues.append(.init(.blocking, "\(target.title) is already running. Quit it first."))
            }
        case .executable, .frameworkProfile:
            if !FileProbe.exists(target.url) {
                issues.append(.init(.blocking, "The executable was not found at \(path)."))
            } else if !FileProbe.isExecutableFile(target.url) {
                issues.append(.init(.blocking, "\(path) is not executable."))
            }
        }

        for var reason in target.unavailableReasons {
            if reason == MacGraphics.requirement { reason = "it" + reason.dropFirst(2) }
            issues.append(.init(.blocking, "\(target.title) cannot start: \(reason.hasSuffix(".") ? String(reason.dropLast()) : reason)."))
        }

        // Flat play needs neither the runtime nor the headset.
        if target.gameSetup != nil, target.playMode == .flat { return issues }
        let choosesRuntime = target.environment["XR_RUNTIME_JSON"] != nil
        if choosesRuntime, target.kind != .nativeGame {
            issues.append(.init(.info, "This app selects its own OpenXR runtime manifest (XR_RUNTIME_JSON)."))
        } else if let monado {
            switch monado.serviceState {
            case .notRegistered:
                issues.append(.init(.warning, "Monado's LaunchAgent is not installed, so the runtime cannot start on demand."))
            case .notLoaded:
                issues.append(.init(.warning, "Monado's LaunchAgent is not loaded, so the runtime cannot start on demand. Load it on the Home screen."))
            default:
                break
            }
            if monado.installState != .installed {
                issues.append(.init(.warning, "Monado is not installed."))
            } else if !monado.isSessionRuntime, !choosesRuntime {
                issues.append(.init(.warning, "Monado is not the OpenXR runtime for apps started from this login session."))
            }
            if monado.headsetState == .notDetected {
                issues.append(.init(.info, "The headset is not connected."))
            }
        }
        return issues
    }

    public static func canLaunch(_ issues: [LaunchIssue]) -> Bool {
        !issues.contains { $0.severity == .blocking }
    }
}
