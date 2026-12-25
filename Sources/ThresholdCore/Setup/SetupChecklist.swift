import Foundation

/// The setup assistant's steps (design §5.9), worked out from state the app already reads.
/// Pure, so the rules are testable without launchd, a network or a headset.
public struct SetupChecklist: Sendable, Equatable {
    public enum StepID: String, Sendable, CaseIterable {
        case stack, service, registration, headset, eyeHeight, controllers, rosetta, developerTools, windowsTools, windowsPlugin
    }

    public enum State: Sendable, Equatable {
        case done(String)
        case needsAction(String)
        /// Blocked until an earlier step is done.
        case waiting(String)
        /// Worth doing, but setup is complete without it.
        case optional(String)
        case checking

        public var detail: String {
            switch self {
            case let .done(text), let .needsAction(text), let .waiting(text), let .optional(text): text
            case .checking: "Checking…"
            }
        }
        public var isDone: Bool { if case .done = self { true } else { false } }
    }

    public struct Step: Identifiable, Sendable, Equatable {
        public var id: StepID
        public var title: String
        public var state: State
        public var required: Bool
    }

    public struct Inputs: Sendable {
        public var installState: MonadoStatus.InstallState?
        public var serviceState: MonadoStatus.ServiceState?
        public var selectsInstalledRuntime: Bool
        public var headsetConnected: Bool
        /// The stack recorded by the last activation, if any.
        public var activeStackID: String?
        public var activeStackHasWindowsPlugin: Bool
        public var recommended: PublishedStack?
        public var catalogueError: String?
        /// True when the user follows experimental stacks, so there is no other channel to suggest.
        public var followsExperimental: Bool = false
        public var wantsWindowsGames: Bool
        public var windows: WindowsSetupRequirements?
        public var windowsPluginInstalled: Bool
        /// What the active (or recommended) stack was tested with on the Windows side.
        public var windowsCompatibility: WindowsCompatibility? = nil
        /// Builds of the CrossOver runners set up in NotProton, e.g. `26.3.0.39832`.
        public var crossOverRunnerBuilds: [String] = []
        public var notProtonVersion: String? = nil
        /// The headset to describe.
        public var headset: HeadsetModel = .assumed
        /// The saved eye height in metres, 0 when unset, or nil when the settings can't be read.
        public var eyeHeight: Double? = nil
        /// Whether games can tell where the controllers are, or nil when nothing is installed.
        public var controllersTracked: Bool? = nil
        /// macOS was updated after setup, and the components chosen then leave out what it can now run.
        public var chosenForOlderMacOS = false

        public init(installState: MonadoStatus.InstallState?, serviceState: MonadoStatus.ServiceState?,
                    selectsInstalledRuntime: Bool, headsetConnected: Bool, activeStackID: String?,
                    activeStackHasWindowsPlugin: Bool, recommended: PublishedStack?, catalogueError: String?,
                    wantsWindowsGames: Bool, windows: WindowsSetupRequirements?, windowsPluginInstalled: Bool,
                    windowsCompatibility: WindowsCompatibility? = nil, crossOverRunnerBuilds: [String] = [],
                    notProtonVersion: String? = nil, followsExperimental: Bool = false,
                    headset: HeadsetModel = .assumed, eyeHeight: Double? = nil, controllersTracked: Bool? = nil) {
            self.installState = installState; self.serviceState = serviceState
            self.selectsInstalledRuntime = selectsInstalledRuntime; self.headsetConnected = headsetConnected
            self.activeStackID = activeStackID; self.activeStackHasWindowsPlugin = activeStackHasWindowsPlugin
            self.recommended = recommended; self.catalogueError = catalogueError
            self.wantsWindowsGames = wantsWindowsGames; self.windows = windows
            self.windowsPluginInstalled = windowsPluginInstalled
            self.windowsCompatibility = windowsCompatibility
            self.crossOverRunnerBuilds = crossOverRunnerBuilds; self.notProtonVersion = notProtonVersion
            self.followsExperimental = followsExperimental
            self.headset = headset; self.eyeHeight = eyeHeight; self.controllersTracked = controllersTracked
        }
    }

    public var steps: [Step]

    public subscript(id: StepID) -> Step? { steps.first { $0.id == id } }

    /// True when a step that setup cannot be complete without needs the user.
    public var needsAttention: Bool {
        steps.contains { step in
            guard step.required else { return false }
            switch step.state {
            case .needsAction, .waiting: return true
            default: return false
            }
        }
    }

    /// What to offer when `recommended` is the newest stack on the user's channel.
    public enum StackOffer: Sendable, Equatable { case install, update, none }

    /// A stack is only an update when it is newer than the active one. After a switch from experimental to
    /// stable, the channel's newest stack can be older than the one in use. A build of the user's own (a
    /// shared build or a trial) has no place in that order, so a published stack replaces it, not updates it.
    public static func offer(_ recommended: String, active: String?) -> StackOffer {
        guard let active else { return .install }
        guard active != recommended else { return .none }
        guard let current = stackOrder(active), let newest = stackOrder(recommended) else { return .install }
        return current.lexicographicallyPrecedes(newest) ? .update : .none
    }

    /// The date and same-day revision in a published stack's ID.
    private static func stackOrder(_ id: String) -> [Int]? {
        guard let channel = PublishedStack.Channel.allCases.first(where: { StackReleaseCatalogue.variant(id, channel: $0) != nil }) else { return nil }
        let numbers = id.dropFirst("stack-\(channel.rawValue)-".count).split(separator: "-").compactMap { Int($0) }
        return numbers.count == 1 ? numbers + [1] : numbers
    }

    /// Below the minimum is unsupported; newer than tested is allowed and said so.
    static func versions(_ inputs: Inputs) -> State {
        let builds = inputs.crossOverRunnerBuilds
        let found = "CrossOver " + (builds.isEmpty ? "(unknown version)" : builds.joined(separator: ", "))
            + " with NotProton " + (inputs.notProtonVersion ?? "(unknown version)")
        // The plugin this app writes has its own floor. Stacks published earlier record a lower one.
        let floor = NotProtonPluginInstaller.minimumNotProtonVersion
        let notProton = inputs.windowsCompatibility?.minimum.notproton
            .flatMap { WindowsCompatibility.isAtLeast($0, floor) ? $0 : nil } ?? floor
        if let version = inputs.notProtonVersion, !WindowsCompatibility.isAtLeast(version, notProton) {
            return .needsAction("NotProton \(version) is too old. Update it to \(notProton) or newer, then check again.")
        }
        guard let compatibility = inputs.windowsCompatibility else {
            return .done("\(found).")
        }
        let minimum = compatibility.minimum
        if let required = minimum.crossover, !builds.isEmpty,
           !builds.contains(where: { WindowsCompatibility.isAtLeast($0, required) }) {
            return .needsAction("NotProton is set up with CrossOver \(builds.joined(separator: ", ")), which is too old. Update CrossOver to \(required) or newer, then set it up again in NotProton.")
        }
        let tested = compatibility.tested.filter { $0.runner == "crossover" }
        if tested.contains(where: { entry in builds.contains(entry.version) && entry.notproton == inputs.notProtonVersion }) {
            return .done("\(found). These versions are tested together.")
        }
        let list = tested.map { "CrossOver \($0.version) with NotProton \($0.notproton ?? "(any version)")" }.joined(separator: "; ")
        return .done("\(found). This should work, but it hasn't been tested." + (list.isEmpty ? "" : " Tested: \(list)."))
    }

    /// Shared builds are identified by a SHA-256; show a short form.
    public static func stackName(_ id: String) -> String {
        ReleaseRepository.isDigest(id) ? "the shared build \(id.prefix(12))" : id
    }

    /// A readable label for stack IDs like `stack-experimental-foveation-20261210-4`.
    public static func friendlyStackName(_ id: String) -> String {
        if ReleaseRepository.isDigest(id) { return "Shared build \(id.prefix(12))" }
        guard id.hasPrefix("stack-") else { return id }
        let parts = id.dropFirst("stack-".count).split(separator: "-").map(String.init)
        guard let channel = parts.first, ["stable", "experimental"].contains(channel) else { return id }
        let rest = Array(parts.dropFirst())
        guard let dateIndex = rest.firstIndex(where: { $0.count == 8 && $0.allSatisfy(\.isNumber) }) else {
            return id
        }
        let variant = rest[..<dateIndex].map { $0.count <= 3 ? $0.uppercased() : $0.capitalized }.joined(separator: " ")
        let dateString = rest[dateIndex]
        let formattedDate = Self.formatStackDate(dateString) ?? dateString
        let revision = dateIndex + 1 < rest.count ? " (rev \(rest[(dateIndex + 1)...].joined(separator: "-")))" : ""
        let label = variant.isEmpty ? channel.capitalized : "\(channel.capitalized) · \(variant)"
        return "\(label) — \(formattedDate)\(revision)"
    }

    private static func formatStackDate(_ yyyymmdd: String) -> String? {
        guard yyyymmdd.count == 8,
              let year = Int(yyyymmdd.prefix(4)),
              let month = Int(yyyymmdd.dropFirst(4).prefix(2)),
              let day = Int(yyyymmdd.dropFirst(6).prefix(2)),
              (1...12).contains(month), (1...31).contains(day) else { return nil }
        let months = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]
        return "\(day) \(months[month - 1]) \(year)"
    }

    public init(_ inputs: Inputs) {
        var steps: [Step] = []
        let installed = inputs.installState == .installed

        // 1. A Monado stack: a curated one, or an install Threshold XR adopted.
        let stack: State
        if inputs.installState == nil {
            stack = .checking
        } else if installed {
            let using = inputs.activeStackID.map { "Using \(Self.friendlyStackName($0))." } ?? "Using the Monado installation already on this Mac."
            if inputs.chosenForOlderMacOS, inputs.recommended != nil {
                stack = .needsAction("macOS has been updated since these were set up. Install them again to play more games.")
            } else if let latest = inputs.recommended, let active = inputs.activeStackID, Self.offer(latest.id, active: active) == .update {
                stack = .done(using + " A newer set is available: \(Self.friendlyStackName(latest.id)).")
            } else {
                stack = .done(using)
            }
        } else if let latest = inputs.recommended {
            stack = .needsAction("Install the software your headset needs: \(Self.friendlyStackName(latest.id)).")
        } else if let error = inputs.catalogueError {
            stack = .needsAction("Couldn't check which components to install. \(error)")
        } else {
            stack = .needsAction(inputs.followsExperimental ? "Nothing has been published yet. Check again later."
                : "There is no stable release yet. You can use the experimental one, which has had less testing.")
        }
        steps.append(Step(id: .stack, title: "VR components", state: stack, required: true))

        // 2. Monado's LaunchAgent, loaded so applications can start it on demand.
        let service: State
        switch inputs.serviceState {
        case nil: service = .checking
        case _ where !installed: service = .waiting("Install the VR components first.")
        case .idle?, .running?: service = .done("Ready. It starts by itself when a game needs it.")
        case .notLoaded?: service = .needsAction("The VR service (Monado) is installed but turned off.")
        case .notRegistered?: service = .needsAction("The VR service (Monado) isn't set up. Install the VR components again from Components.")
        case let .unknown(text)?: service = .needsAction("macOS reports an unexpected state for the VR service: \(text)")
        }
        steps.append(Step(id: .service, title: "VR service", state: service, required: true))

        // 3. OpenXR applications find this Monado.
        let registration: State = inputs.installState == nil ? .checking
            : !installed ? .waiting("Install the VR components first.")
            : inputs.selectsInstalledRuntime ? .done("Games and apps use Threshold XR's VR runtime.")
            : .needsAction("Games and apps are set to use a different OpenXR runtime.")
        steps.append(Step(id: .registration, title: "Default VR runtime", state: registration, required: true))

        // 4. The headset. Setup does not depend on it.
        steps.append(Step(id: .headset, title: "Headset", state: inputs.headsetConnected
            ? .done("\(inputs.headset.name) connected.") : .optional("\(inputs.headset.connection) when you're ready to play. You can finish setup without it."),
            required: false))

        // 5. What games need to know about the player and the controllers. Games run without them.
        if installed, let height = inputs.eyeHeight {
            steps.append(Step(id: .eyeHeight, title: "Your eye height", state: height > 0
                ? .done("\(height.formatted(.number.precision(.fractionLength(2)))) m. Games use it to find the floor.")
                : .optional("Measure from the floor to your eyes, standing up. It is about 11 cm less than your height. Without it, the floor may be at the wrong level in games."),
                required: false))
        }
        if installed, inputs.controllersTracked == false, inputs.headset.has(.trackedControllers) {
            steps.append(Step(id: .controllers, title: "Controllers", state:
                .optional("Games can tell which way your controllers point, but not where they are. Install newer VR components when there are some, or see Controllers on the Headset page."),
                required: false))
        }

        guard inputs.wantsWindowsGames else { self.steps = steps; return }

        // Windows VR games from Steam, through NotProton.
        let rosetta: State = switch inputs.windows?.rosettaReceiptFound {
        case nil where inputs.windows == nil: .checking
        case true?: .done("Installed.")
        case false?: .needsAction("Install Rosetta, Apple's software for running Intel apps, then check again.")
        case nil: .optional("Couldn't check for Rosetta. Windows games need it.")
        }
        steps.append(Step(id: .rosetta, title: "Rosetta", state: rosetta, required: true))

        // The tools prepare the plugin, so a plugin that already matches does not need them yet.
        let pluginMatches = inputs.windowsPluginInstalled && (inputs.activeStackID == nil || inputs.activeStackHasWindowsPlugin)
        let developerTools: State = switch inputs.windows?.developerToolsFound {
        case nil: .checking
        case true?: .done("Installed.")
        case false? where pluginMatches: .optional("Not installed. Threshold XR needs these the next time it updates Windows support.")
        case false?: .needsAction("Install Apple's free command line tools, which Threshold XR uses to prepare Windows support, then check again.")
        }
        steps.append(Step(id: .developerTools, title: "Apple command line tools", state: developerTools, required: true))

        let tools: State
        if let windows = inputs.windows {
            var missing: [String] = []
            if !windows.crossOverFound { missing.append("CrossOver") }
            if !windows.notProtonConfigured { missing.append("NotProton") }
            tools = missing.isEmpty ? Self.versions(inputs)
                : .needsAction("Install " + missing.joined(separator: " and ")
                    + (windows.notProtonConfigured ? "" : ", and follow NotProton's own setup") + ". Then check again.")
        } else {
            tools = .checking
        }
        steps.append(Step(id: .windowsTools, title: "CrossOver and NotProton", state: tools, required: true))

        let plugin: State
        if !installed || !tools.isDone || (!developerTools.isDone && !pluginMatches) {
            plugin = .waiting("Finish the steps above first.")
        } else if pluginMatches {
            plugin = .done("Installed.")
        } else if inputs.windowsPluginInstalled {
            plugin = .needsAction("The plugin belongs to a different set of components. Update it to match.")
        } else {
            plugin = .needsAction("Install the plugin that connects Windows games to your headset.")
        }
        steps.append(Step(id: .windowsPlugin, title: "Threshold XR plugin for NotProton", state: plugin, required: true))
        self.steps = steps
    }
}
