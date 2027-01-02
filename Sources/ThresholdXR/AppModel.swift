import AppKit
import Foundation
import Observation
import OSLog
import ThresholdCore

let log = Logger(subsystem: "com.thresholdxr.app", category: "app")

/// One line in the in-app activity log shown on the Diagnostics screen.
struct ActivityEntry: Identifiable, Sendable {
    enum Level: Sendable { case info, warning, error }
    let id = UUID()
    let date = Date()
    let level: Level
    let message: String
}

/// An error shown to the user, with what to try next.
struct UserFacingError: Identifiable, Equatable {
    let id = UUID()
    let title: String
    let message: String
    let suggestion: String?

    init(_ title: String, _ error: Error) {
        self.title = title
        self.message = error.localizedDescription
        self.suggestion = (error as? LocalizedError)?.recoverySuggestion
    }

    init(_ title: String, message: String, suggestion: String? = nil) {
        self.title = title
        self.message = message
        self.suggestion = suggestion
    }
}

enum ServiceAction: String, Sendable {
    case start = "Starting"
    case stop = "Stopping"
    case forceStop = "Force-stopping"
    case restart = "Restarting"
    case load = "Loading"
    case reload = "Reloading"
    case query = "Querying"
    case activateStack = "Activating Stack"
    case rollBackStack = "Restoring Stack"
    case installStack = "Installing Stack"
    case installWindowsPlugin = "Installing Windows Plugin"
    case applyLocalBuilds = "Applying Local Builds"
    case applyMonadoPreset = "Applying Preset"
}

/// UI state for the app. Business logic lives in ThresholdCore; this type
/// only schedules work and publishes results.
@MainActor
@Observable
final class AppModel {
    let preferences = AppPreferences()
    private(set) var headsetAudioState = HeadsetAudioState()
    @ObservationIgnored private(set) lazy var headsetMediaKeys: HeadsetMediaKeys = HeadsetMediaKeys { [weak self] key, uid in
        self?.headsetAudio.handleMediaKey(key, outputUID: uid)
    }
    @ObservationIgnored private(set) lazy var headsetAudio = HeadsetAudioController(
        directory: context.support("Headset Audio")
    ) { [weak self] state in
        Task { @MainActor in
            guard let self else { return }
            self.headsetAudioState = state
            self.headsetMediaKeys.update(state)
        }
    }

    private(set) var context: DiscoveryContext
    private(set) var controller: MonadoController

    var monado: MonadoStatus?
    var components: [ComponentStatus] = []
    var isDiscoveringComponents = false
    private(set) var externalComponentRegistrations: [ExternalComponentRegistration] = []
    let releaseInstaller = ReleaseInstaller(root: ReleaseInstaller.defaultRoot())
    let packageManager = LocalPackageManager()
    var localPackages: LocalPackageManager.Listing?
    var isManagingPackages = false
    var packagePrunePlan: LocalPackageManager.PrunePlan?
    var installedReleaseStacks: [InstalledReleaseStack] = []
    var isInstallingRelease = false
    var stackActivationStatus: StackActivation.Status?
    private(set) var localBuildOverrides: LocalBuildOverrides?
    private var stackRevision = 0
    var stackActivationError: UserFacingError?
    var systemRuntimeError: UserFacingError?
    private(set) var isRegisteringSystemRuntime = false
    /// Changes when a headset's display is shown or hidden.
    private(set) var headsetDisplayRevision = 0
    var headsetDisplayError: UserFacingError?
    var isSwitchingStack: Bool { [.activateStack, .rollBackStack, .installStack, .installWindowsPlugin, .applyLocalBuilds].contains(busyAction) }

    // MARK: Setup assistant (design §5.9)

    var showSetupAssistant = false
    var showAdvancedSettings = false {
        didSet { preferences.showAdvancedSettings = showAdvancedSettings }
    }
    var showDeveloperOptions = false {
        didSet { preferences.showDeveloperOptions = showDeveloperOptions }
    }
    var wantsWindowsGames = false {
        didSet {
            preferences.wantsWindowsGames = wantsWindowsGames
            if wantsWindowsGames { Task { await refreshWindowsRequirements() } }
        }
    }
    var followExperimentalStacks = false {
        didSet {
            preferences.followExperimentalStacks = followExperimentalStacks
            Task { await checkRecommendedStack() }
        }
    }
    private(set) var recommendedStack: StackReleaseCheck?
    /// Recent experimental stacks, while following the experimental channel.
    private(set) var recentStacks: RecentStacks?
    private(set) var isCheckingRecommendedStack = false
    private(set) var windowsRequirements: WindowsSetupRequirements?
    private(set) var windowsPluginInstalled = false
    private(set) var crossOverRunnerBuilds: [String] = []
    private(set) var notProtonVersion: String?
    private(set) var notProtonCapabilities: NotProtonGameSettings.Capabilities?
    var lastWindowsPluginMessage: String?
    @ObservationIgnored private let stackCatalogue = StackReleaseCatalogue()

    var setupChecklist: SetupChecklist {
        let active = stackActivationStatus?.active
        var inputs = SetupChecklist.Inputs(
            installState: monado?.installState, serviceState: monado?.serviceState,
            selectsInstalledRuntime: monado?.isSessionRuntime ?? false,
            headsetConnected: monado.map { ![.notDetected, .lookingOverWiFi].contains($0.headsetState) } ?? false,
            activeStackID: active?.stackID, activeStackHasWindowsPlugin: active?.composition != nil,
            recommended: recommendedStack?.stack, catalogueError: recommendedStack?.error,
            wantsWindowsGames: wantsWindowsGames, windows: windowsRequirements,
            windowsPluginInstalled: windowsPluginInstalled,
            windowsCompatibility: windowsCompatibility,
            crossOverRunnerBuilds: crossOverRunnerBuilds, notProtonVersion: notProtonVersion,
            followsExperimental: followExperimentalStacks,
            headset: headsetModel, eyeHeight: monadoSettings.isEmpty ? nil : savedSetting("monado.floorEyeHeight")?.decimal,
            controllersTracked: monado?.installation.isInstalled == true ? controllerCalibration.tracksPosition : nil)
        inputs.chosenForOlderMacOS = monado?.installation.usesMoltenVKNeedlessly ?? false
        return SetupChecklist(inputs)
    }

    /// A newer stack on the channel the user follows than the one in use.
    var availableUpdate: PublishedStack? {
        guard let stack = recommendedStack?.stack, let active = stackActivationStatus?.active?.stackID,
              SetupChecklist.offer(stack.id, active: active) == .update else { return nil }
        return stack
    }

    /// The active published stack's Windows information, otherwise the recommended stack's.
    private var windowsCompatibility: WindowsCompatibility? {
        let active = stackActivationStatus?.active?.stackID
        return installedReleaseStacks.first { $0.id == active }?.stack.windows ?? recommendedStack?.stack?.stack.windows
    }

    var notProtonIsTooOld: Bool {
        notProtonVersion.map { !WindowsCompatibility.isAtLeast($0, NotProtonPluginInstaller.minimumNotProtonVersion) } ?? false
    }

    func checkRecommendedStack() async {
        guard !isCheckingRecommendedStack else { return }
        isCheckingRecommendedStack = true
        defer { isCheckingRecommendedStack = false }
        var channel: PublishedStack.Channel { followExperimentalStacks ? .experimental : .stable }
        repeat {
            recommendedStack = await stackCatalogue.latest(channel)
            recentStacks = channel == .experimental ? await stackCatalogue.recent(.experimental) : nil
        } while recommendedStack?.channel != channel
    }

    func refreshWindowsRequirements() async {
        let context = context
        let crossOver = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.codeweavers.CrossOver")
        windowsRequirements = await WindowsSetupRequirements.check(context: context, registeredCrossOver: crossOver)
        let notProton = NotProtonPluginInstaller(context: context)
        windowsPluginInstalled = notProton.isPluginInstalled
        var seenBuilds: Set<String> = []
        crossOverRunnerBuilds = notProton.runners.map(\.build).filter { seenBuilds.insert($0).inserted }
        notProtonVersion = notProton.notProtonVersion
        notProtonCapabilities = await Task.detached { NotProtonGameSettings(context: context).capabilities }.value
    }

    /// Everything the assistant reads, checked again.
    func refreshSetup() async {
        refreshStackActivation()
        await refreshStatus()
        installedReleaseStacks = await releaseInstaller.installedStacks()
        if wantsWindowsGames { await refreshWindowsRequirements() }
        else {
            let context = context
            windowsPluginInstalled = NotProtonPluginInstaller(context: context).isPluginInstalled
            notProtonCapabilities = await Task.detached { NotProtonGameSettings(context: context).capabilities }.value
        }
        await checkRecommendedStack()
    }

    /// Opens the assistant at launch when setup is incomplete. Developers manage stacks themselves.
    private func showSetupAssistantIfNeeded() {
        guard !showDeveloperOptions, DebugSnapshot.outputDirectory == nil else { return }
        if setupChecklist.needsAttention { showSetupAssistant = true }
    }

    /// Any UEVR release folder previously saved by the composer, if still valid.
    var savedUEVRFolder: URL? { NotProtonOverrideCommand.savedUEVRFolder(.standard) }

    /// Downloads, verifies and activates a published stack in one operation.
    /// Automatically updates the Windows Steam plugin alongside Monado when NotProton is configured.
    func installAndActivate(_ published: PublishedStack) async {
        let context = context
        let installer = releaseInstaller
        // Without Apple's tools the plugin cannot be prepared; its own step installs it afterwards.
        let hasTools = await DeveloperTools.isInstalled()
        let autoWindows = (wantsWindowsGames || windowsPluginInstalled) && hasTools
        let uevr = savedUEVRFolder
        await switchStack(.installStack) { activation in
            let outcome = try await CuratedStackSetup(context: context, installer: installer, activation: activation)
                .installAndActivate(published, autoComposeWindowsPlugin: autoWindows, uevr: uevr)
            var message = "\(outcome.downloaded ? "Installed and activated" : "Activated") \(published.id) (Monado \(outcome.receipt.buildTag))."
            if outcome.windowsPluginUpdated {
                message += " Updated the Windows Steam plugin; the next Windows game launch uses it."
            }
            return message
        }
        await refreshReleaseStacks()
        await refreshSetup()
    }

    /// Automatically composes and installs the NotProton plugin for the active release stack.
    func installWindowsPluginForActiveStack() async {
        guard busyAction == nil else { return }
        let installed = await releaseInstaller.installedStacks().sorted { $0.id > $1.id }
        let activeID = stackActivationStatus?.active?.stackID
        guard let targetStack = installed.first(where: { $0.id == activeID }) else {
            stackActivationError = UserFacingError(
                "No active release stack",
                message: "Activate a release stack first, or use Customize to build from external folders."
            )
            return
        }
        let context = context
        let installer = releaseInstaller
        let uevr = savedUEVRFolder
        lastWindowsPluginMessage = nil
        let resultMessage = await switchStack(.installWindowsPlugin) { activation in
            let store = NotProtonComponentStore(context: context)
            let components = await installer.installedComponents()
            let auto = try await store.autoCompose(stack: targetStack.stack, installed: components, uevr: uevr)
            let receipt = try await activation.activate(release: targetStack, composition: auto.composition)
            var features = ["Direct3D 11"]
            if auto.vulkan { features.append("Vulkan") }
            if auto.opengl { features.append("OpenGL") }
            if auto.fex { features.append("FEX") }
            if auto.uevr { features.append("UEVR") }
            let detail = "Installed for \(auto.tools.joined(separator: ", ")) (\(features.joined(separator: ", "))). Restart Steam to load it."
            return "Updated NotProton plugin for \(targetStack.id) (Monado \(receipt.buildTag)): \(detail)"
        }
        if let resultMessage {
            lastWindowsPluginMessage = resultMessage.components(separatedBy: "): ").last ?? resultMessage
        }
        await refreshSetup()
    }
    let buildCatalogue = BuildCatalogueController()
    /// The VR game catalogue page's data.
    let vrCatalogue = VRCatalogueController()
    /// An application another page asked Applications to scroll to (a launch target id).
    var applicationToReveal: String?
    /// The application Applications highlights briefly after scrolling to it.
    var highlightedApplication: String?

    /// The launch target that starts this Steam game, if Applications lists it.
    func applicationTarget(steamAppIDs: [UInt32]) -> LaunchTarget? {
        let ids = Set(steamAppIDs)
        return applications.targets.first { $0.steamAppID.map(ids.contains) == true }
    }
    let steamBridgeBuild = SteamBridgeBuildController()
    var wineSetup = WineSetupController()

    func refreshReleaseStacks() async {
        installedReleaseStacks = await releaseInstaller.installedStacks()
        buildCatalogue.installed = await releaseInstaller.installedComponents()
        await refreshLocalPackages()
    }

    func refreshStackActivation() {
        let activation = StackActivation(context: context)
        do { stackActivationStatus = try activation.status() }
        catch { stackActivationError = UserFacingError("Could not read the stack receipt", error) }
        windowsPluginInstalled = NotProtonPluginInstaller(context: context).isPluginInstalled
        localBuildOverrides = try? activation.localBuildOverrides()
    }

    func activateStack(localID: String?, release: InstalledReleaseStack?, composition: URL?) async {
        let context = context
        let installer = releaseInstaller
        let autoWindows = wantsWindowsGames
        let uevr = savedUEVRFolder
        await switchStack(.activateStack) { activation in
            let receipt: StackActivation.Receipt
            if let localID { receipt = try await activation.activate(localStackID: localID, composition: composition) }
            else if let release, let composition {
                receipt = try await activation.activate(release: release, composition: composition)
            } else if let release {
                receipt = try await CuratedStackSetup(context: context, installer: installer, activation: activation)
                    .activateInstalled(release, autoComposeWindowsPlugin: autoWindows, uevr: uevr)
            }
            else { throw ReleaseError.invalid("Choose an installed stack.") }
            return receipt.composition == nil ? "Activated Monado \(receipt.buildTag). The Windows plugin was not changed."
                : "Activated Monado \(receipt.buildTag) and its NotProton plugin."
        }
    }

    func tryComponent(base: InstalledReleaseStack, component: String, tag: String,
                      knownPin: ReleaseStack.Pin?, updatePlugin: Bool) async -> String? {
        let context = context, installer = releaseInstaller, uevr = savedUEVRFolder
        let result = await switchStack(.installStack) { activation in
            let pin: ReleaseStack.Pin
            if let knownPin {
                pin = knownPin
            } else {
                let check = await GitHubBuildCatalogue().check(component: component, tag: tag)
                guard let build = check.build else {
                    throw ReleaseError.invalid(check.error ?? "No complete release for \(tag).")
                }
                pin = build.pin
            }
            let receipt = try await CuratedStackSetup(context: context, installer: installer, activation: activation)
                .activateTrial(base: base, replacing: pin, updatePlugin: updatePlugin, uevr: uevr)
            return "Testing \(pin.component) \(pin.tag) on \(base.id)." +
                (receipt.composition == nil ? "" : " Updated the NotProton plugin.")
        }
        await refreshReleaseStacks()
        return result
    }

    var componentLog = ""

    private func startComponentLog(_ message: String) -> @Sendable (String) -> Void {
        componentLog = message + "\n"
        return { [weak self] chunk in
            Task { @MainActor in
                guard let self else { return }
                self.componentLog = String((self.componentLog + chunk).suffix(32_768))
            }
        }
    }

    func restoreXrizer() async -> String? {
        await switchStack(.applyLocalBuilds) { activation in
            try await activation.restoreXrizer()
            return "Restored the previous xrizer choices. Restart affected apps and Steam."
        }
    }

    func applyLocalBuildOverrides(_ paths: [LocalBuildOverrides.Component: URL],
                                  windows: [NotProtonComponentStore.Role: URL]?) async -> String? {
        let output = startComponentLog("Checking local build paths…")
        let uevr = savedUEVRFolder
        return await switchStack(.applyLocalBuilds) { activation in
            try await activation.applyLocalBuildOverrides(paths, windows: windows, uevr: uevr, log: output)
            return windows == nil ? "Native choices applied. Relaunch affected apps." :
                "Choices applied. The next Windows game launch uses the updated NotProton plugin."
        }
    }

    func rollBackStack() async {
        await switchStack(.rollBackStack) { activation in
            _ = try await activation.rollback()
            return "Restored the previous Monado and NotProton configuration."
        }
    }

    @discardableResult
    private func switchStack(_ action: ServiceAction,
                             operation: @escaping @Sendable (StackActivation) async throws -> String) async -> String? {
        guard busyAction == nil, !isManagingPackages, !isInstallingRelease, buildCatalogue.installing == nil else { return nil }
        busyAction = action
        stackRevision += 1
        defer { busyAction = nil }
        let activation = StackActivation(context: context)
        var outcome: String?
        do {
            let message = try await Task.detached { try await operation(activation) }.value
            record(.info, message)
            outcome = message
        }
        catch {
            record(.error, error.localizedDescription)
            let title = switch action {
            case .installStack: "Could not install the stack"
            case .installWindowsPlugin: "Could not install the Windows plugin"
            case .activateStack: "Could not activate stack"
            case .applyLocalBuilds: "Could not apply local builds"
            default: "Could not restore stack"
            }
            stackActivationError = UserFacingError(title, error)
        }
        stackRevision += 1
        refreshStackActivation()
        await refreshStatus(duringStackSwitch: true)
        await refreshLocalPackages()
        let context = context
        if let problem = await Task.detached(operation: { SteamVersionSetup.refreshTool(context: context) }).value {
            record(.warning, "Could not update the Steam compatibility tool: \(problem)")
        }
        await discoverComponents()
        return outcome
    }

    /// Switching the service or Windows integration requires confirmation.
    var stackToActivate: InstalledReleaseStack?

    func setPreparedWindowsProfile(_ source: URL?) async throws {
        guard !isManagingPackages, !isSwitchingStack else {
            throw ReleaseError.invalid("Wait for the current package or stack change to finish.")
        }
        isManagingPackages = true
        defer { isManagingPackages = false }
        if let source {
            let profile = try await Task.detached {
                try PreparedWindowsXRProfile(data: Data(contentsOf: source))
            }.value
            let temporary = FileManager.default.temporaryDirectory.appending(path: "threshold-selection-\(UUID().uuidString).json")
            defer { try? FileManager.default.removeItem(at: temporary) }
            try profile.write(to: temporary)
            try await packageManager.select(temporary)
            record(.info, "Selected \(profile.integration.displayName) profile \(profile.id). Existing runtimes and prefixes were not changed.")
        } else {
            try await packageManager.clearPreparedRoute()
            record(.info, "Cleared the prepared Windows XR profile.")
        }
        await refreshLocalPackages()
        await discoverComponents()
    }

    func clearLaunchStack() async {
        do {
            try await packageManager.clear()
            await refreshLocalPackages()
            await discoverComponents()
        } catch { self.error = UserFacingError("Could not clear launch stack", error) }
    }

    func refreshLocalPackages() async {
        do { localPackages = try await packageManager.list() }
        catch { record(.warning, "Could not read local packages: \(error.localizedDescription)") }
        localBuildOverrides = try? StackActivation(context: context).localBuildOverrides()
    }

    func managePackages(_ message: String,
                        operation: @Sendable (LocalPackageManager) async throws -> Void) async {
        guard !isManagingPackages, !isSwitchingStack else { return }
        isManagingPackages = true
        defer { isManagingPackages = false }
        do {
            try await operation(packageManager)
            await refreshLocalPackages()
            await discoverComponents()
            record(.info, message)
        } catch { self.error = UserFacingError("Could not update shared packages", error) }
    }

    func previewPackageCleanup() async {
        do { packagePrunePlan = try await packageManager.prune() }
        catch { self.error = UserFacingError("Could not inspect old packages", error) }
    }

    func installReleaseStack(_ url: URL) async {
        guard !isInstallingRelease else { return }
        isInstallingRelease = true
        defer { isInstallingRelease = false }
        do {
            let stack = try JSONDecoder().decode(ReleaseStack.self, from: Data(contentsOf: url))
            try await releaseInstaller.install(stack)
            await refreshReleaseStacks()
            record(.info, "Installed release stack \(stack.id). Its files are available in the Components folder.")
            stackToActivate = installedReleaseStacks.first { $0.id == stack.id }
        } catch {
            self.error = UserFacingError("Could not install release stack", error)
        }
    }
    var busyAction: ServiceAction?
    /// Set when a stop request timed out, so the UI can offer SIGKILL.
    var offerForceStop = false
    var error: UserFacingError?
    var activity: [ActivityEntry] = []

    var monadoSettings: [MonadoSettingValue] = []
    var monadoSettingsError: String?
    var monadoSettingDrafts: [String: DraftChange] = [:]
    var lastBackup: URL?

    // MARK: Play Area & Calibration

    enum CalibrationTaskKind: Equatable {
        case roomScanSetup
        case drawBoundary
        case reviewBoundary
        case senseCapture
        case senseSolve
        case eyeSetup(EyeSetupMode)
    }

    private(set) var savedPlayArea: SavedPlayArea?
    private(set) var calibrationCapabilities = CalibrationCapabilities()
    private(set) var playAreaPrerequisites = PlayAreaPrerequisites(cameraStreams: false, wsiPassthrough: false, playArea: false)
    /// Non-nil when headset cameras were enabled temporarily for play-area setup, storing the changes to restore them.
    private(set) var temporaryPlayAreaRestoreChanges: [String: SettingValue?]?
    var hasTemporaryPlayAreaCameras: Bool { temporaryPlayAreaRestoreChanges != nil }
    private(set) var defaultNominalSenseCalibration: URL?
    private(set) var controllerCalibration = ControllerCalibration.none
    private(set) var activeCalibrationTask: CalibrationTaskKind?
    private(set) var liveRoomScanProgress: RoomScanProgress?
    private(set) var liveSenseCalProgress: SenseCalCaptureProgress?
    private(set) var calibrationMessage: String?
    private(set) var calibrationError: String?
    private(set) var showsPlayAreaFeedback = true
    @ObservationIgnored private var calibrationCancellationRequested = false
    private(set) var lastSenseCalReport: SenseCalibrateReport?
    private(set) var lastSenseCalOutputURL: URL?
    private(set) var eyeSetupExecutable: URL?
    private(set) var supportsLiveGazeFit = false
    private(set) var eyeSetupStatus: EyeSetupStatus?
    private(set) var eyeSetupMessage: String?
    private(set) var eyeSetupError: String?
    private(set) var eyeCalibrationModified: Date?
    @ObservationIgnored private var activeCalibrationSession: StreamingCommandSession?
    /// Threshold Home's catalog and threshold-runtime's applications, shared with Threshold Home.
    var applications = ApplicationCatalog()

    /// Direct launches and their status.
    let launches: LaunchCoordinator
    private var lastLaunchPhases: [UUID: LaunchRecord.Phase] = [:]

    private var refreshTask: Task<Void, Never>?
    private var lastServiceState: MonadoStatus.ServiceState?

    init() {
        let context = DiscoveryContext.current(
            workspaceRoot: preferences.workspaceRoot,
            windowsRigRoot: preferences.windowsRigRoot,
            pathOverrides: preferences.pathOverrides
        )
        self.context = context
        // One data folder: move anything left under the old `ThresholdXR` name.
        do { try SupportFolderMigration.migrate(context: context) }
        catch { NSLog("Threshold XR: support folder migration: \(error.localizedDescription)") }
        self.controller = MonadoController(context: context, policy: Self.policy(from: preferences))
        self.externalComponentRegistrations = preferences.externalComponentRegistrations
        showAdvancedSettings = preferences.showAdvancedSettings
        showDeveloperOptions = preferences.showDeveloperOptions
        wantsWindowsGames = preferences.wantsWindowsGames
        followExperimentalStacks = preferences.followExperimentalStacks
        self.launches = LaunchCoordinator(
            launcher: DirectLauncher(inheritsRuntimeEnvironment: false),
            crashFinder: CrashReportFinder(home: context.homeDirectory),
            logDirectory: LaunchLog.defaultDirectory(home: context.homeDirectory)
        )
        launches.onChange = { [weak self] record in self?.noteLaunchChange(record) }
    }

    private static func policy(from preferences: AppPreferences) -> RuntimeQueryPolicy {
        RuntimeQueryPolicy(automaticQueriesEnabled: preferences.automaticRuntimeQueries)
    }

    // MARK: Lifecycle

    func start() {
        guard refreshTask == nil else { return }
        headsetAudio.start()
        headsetMediaKeys.refreshPermission()
        record(.info, "Threshold XR started. Monado is managed through its existing LaunchAgent and is never stopped when this app quits.")
        Task {
            do { try await packageManager.installCommandLineTools() }
            catch { record(.warning, "Could not install package CLI: \(error.localizedDescription)") }
            await discoverComponents()
            // Finish anything a quit interrupted, such as putting Steam's Play back to flat.
            guard DebugSnapshot.outputDirectory == nil else { return }
            let context = context
            for problem in await Task.detached(operation: {
                GameSetup.settleAll(context: context) + RecommendedSettings.settleAll(context: context)
            }).value {
                record(.warning, "Could not update the game settings for \(problem)")
            }
            if let problem = await Task.detached(operation: { SteamVersionSetup.refreshTool(context: context) }).value {
                record(.warning, "Could not update the Steam compatibility tool: \(problem)")
            }
        }
        Task {
            refreshStackActivation()
            await refreshStatus()
            showSetupAssistantIfNeeded()
            await refreshSetup()
        }
        buildCatalogue.start(installer: releaseInstaller)
        refreshTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                if !self.isSwitchingStack { await self.refreshStatus() }
                // Follow launches closely while one is starting or running.
                let active = self.launches.records.contains { $0.phase.isActive }
                let interval = active ? min(1, self.preferences.refreshInterval) : self.preferences.refreshInterval
                try? await Task.sleep(for: .seconds(interval))
            }
        }
    }

    /// Rebuilds the discovery context after preferences or overrides change.
    func setAutomaticRuntimeQueries(_ on: Bool) {
        guard let descriptor = SettingsCatalog.descriptor(id: AppPreferences.Key.automaticRuntimeQueries) else { return }
        try? preferences.set(.bool(on), for: descriptor)
        preferencesChanged()
    }

    func preferencesChanged() {
        context = DiscoveryContext.current(
            workspaceRoot: preferences.workspaceRoot,
            windowsRigRoot: preferences.windowsRigRoot,
            pathOverrides: preferences.pathOverrides
        )
        controller = MonadoController(context: context, policy: Self.policy(from: preferences))
        Task {
            await refreshStatus()
            await discoverComponents()
        }
    }

    // MARK: Status

    func refreshStatus(explicitQuery: Bool = false, duringStackSwitch: Bool = false) async {
        guard duringStackSwitch || !isSwitchingStack else { return }
        let revision = stackRevision
        let trackAudio = headsetAudioState.automaticRouting && preferences.automaticRuntimeQueries
        var status = await controller.refresh(explicitQuery: explicitQuery, trackImmersiveSessions: trackAudio)
        guard revision == stackRevision else { return }
        headsetAudio.observeSession(active: trackAudio ? status.immersiveAudioSessionActive : false)
        noteTransitions(to: status)
        if !status.isServiceRunning { offerForceStop = false }
        monado = status
        do {
            if try SystemRuntimeRegistration.sync(status.installation.runtimeManifest, context: context) {
                record(.info, "Applications outside Threshold XR now use the same Monado.")
                status = await controller.refresh(explicitQuery: false, trackImmersiveSessions: trackAudio)
                guard revision == stackRevision else { return }
                monado = status
            }
        } catch {
            record(.warning, "Could not update the system OpenXR runtime: \(error.localizedDescription)")
        }
        launches.observe(status)
        connectToHomeIfRunning()
        // Recheck on normal refreshes so a busy Home can finish its foreground session first.
        if !isSwitchingStack, homeBusy == nil,
           homeStatus?.needsRestartAfterSwitch(to: status.registration) == true, thresholdHomeAvailable {
            record(.info, "Restarting Threshold Home to use the active OpenXR runtime.")
            restartThresholdHome()
        }
        loadMonadoSettings(status: status)
        refreshCalibrationState(from: status)
    }

    /// Makes the Monado Threshold XR uses the OpenXR runtime apps find. For this user it needs
    /// no password; system-wide, macOS asks for an administrator's. Previous registrations
    /// are kept beside the new one.
    func registerSystemRuntime(systemWide: Bool) async {
        guard !isRegisteringSystemRuntime, let status = monado, let runtime = status.installation.runtimeManifest else { return }
        isRegisteringSystemRuntime = true
        defer { isRegisteringSystemRuntime = false }
        let context = self.context
        do {
            try SystemRuntimeRegistration.write(runtime, context: context)
            if systemWide {
                let directory = SystemRuntimeRegistration.systemDirectory(status.registration)
                let script = SystemRuntimeRegistration.installScript(
                    manifest: SystemRuntimeRegistration.manifestURL(context: context), directory: directory)
                let prompt = "Threshold XR will link active_runtime.json in \(directory.path) to its Monado runtime "
                    + "manifest, so OpenXR apps that do not read your account's settings also use the Monado from your active stack. "
                    + "The current files are kept with “\(SystemRuntimeRegistration.backupSuffix)” added to their names."
                guard try runAsAdministrator(script, prompt: prompt) else { return }
                record(.info, "Registered Threshold XR's Monado as the system-wide OpenXR runtime in \(directory.path).")
            } else {
                try await Task.detached { try SystemRuntimeRegistration.registerForUser(context: context) }.value
                record(.info, "Registered Threshold XR's Monado as your OpenXR runtime in \(SystemRuntimeRegistration.userDirectory(context: context).path).")
            }
        } catch {
            record(.error, error.localizedDescription)
            systemRuntimeError = UserFacingError("Could not change the OpenXR runtime", error)
        }
        await refreshStatus()
    }

    /// Shows or hides a headset's display, which macOS asks for an administrator's password for.
    func setHeadsetDisplay(_ display: HeadsetDisplayOverride, name: String, shown: Bool) {
        let prompt = shown
            ? "Threshold XR will let macOS show the \(name)'s display, which it hides because it is a headset's. It writes \(display.file(in: HeadsetDisplayOverride.localFolder).path)."
            : "Threshold XR will remove \(display.file(in: HeadsetDisplayOverride.localFolder).path), so macOS hides the \(name)'s display again."
        do {
            guard try runAsAdministrator(shown ? display.showScript() : display.hideScript(), prompt: prompt) else { return }
            record(.info, shown ? "macOS now shows the \(name)'s display." : "macOS hides the \(name)'s display again.")
        } catch {
            record(.error, error.localizedDescription)
            headsetDisplayError = UserFacingError("Could not change the headset's display", error)
        }
        headsetDisplayRevision += 1
    }

    /// Runs a shell script as an administrator. Returns false if the user cancelled.
    private func runAsAdministrator(_ script: String, prompt: String) throws -> Bool {
        // NSAppleScript runs in this process, so the dialog names Threshold XR.
        var failure: NSDictionary?
        NSAppleScript(source: SystemRuntimeRegistration.administratorAppleScript(script, prompt: prompt))?
            .executeAndReturnError(&failure)
        guard let failure else { return true }
        if failure[NSAppleScript.errorNumber] as? Int == -128 { return false }
        throw ApplicationEditingError.invalid(failure[NSAppleScript.errorMessage] as? String ?? "The administrator script failed.")
    }

    func discoverComponents() async {
        isDiscoveringComponents = true
        defer { isDiscoveringComponents = false }
        let context = self.context
        let installation = monado?.installation
        // Discovery reads and scans files; keep it off the main thread.
        let revision = stackRevision
        let showsUnreleased = showDeveloperOptions
        let detected = await Task.detached(priority: .userInitiated) {
            ComponentDiscovery(context: context).discoverAll(monado: installation)
        }.value
        // threshold-run --list reads profiles and checks component files; off the main thread.
        let catalog = await Task.detached(priority: .userInitiated) {
            ApplicationCatalog.load(context: context, showsUnreleased: showsUnreleased)
        }.value
        guard revision == stackRevision else { return }
        components = detected
        applications = catalog
    }

    private func noteTransitions(to status: MonadoStatus) {
        let state = status.serviceState
        defer { lastServiceState = state }
        guard let previous = lastServiceState, previous != state else { return }
        switch (previous, state) {
        case (.running, .idle):
            if let job = status.job, job.lastExitWasAbnormal {
                let detail = [job.lastExitCode.map { "exit code \($0)" }, job.lastTerminatingSignal].compactMap { $0 }.joined(separator: ", ")
                record(.warning, "Monado exited unexpectedly (\(detail)). See the service log.")
            } else {
                record(.info, "Monado stopped.")
            }
        case let (_, .running(pid)):
            record(.info, "Monado is running (pid \(pid)).")
        case (_, .notLoaded):
            record(.warning, "Monado's LaunchAgent is no longer loaded.")
        default:
            break
        }
    }

    // MARK: Service control

    func perform(_ action: ServiceAction) {
        guard busyAction == nil, ![.activateStack, .rollBackStack, .installStack, .installWindowsPlugin, .applyLocalBuilds, .applyMonadoPreset].contains(action) else { return }
        busyAction = action
        Task {
            defer { busyAction = nil }
            do {
                switch action {
                case .start: try await controller.start()
                case .stop: try await controller.stop()
                case .forceStop: try await controller.forceStop()
                case .restart: try await controller.restart()
                case .load: try await controller.load()
                case .reload: try await controller.reload()
                case .query, .activateStack, .rollBackStack, .installStack, .installWindowsPlugin, .applyLocalBuilds, .applyMonadoPreset: break
                }
                if action == .stop || action == .forceStop { offerForceStop = false }
                if action != .query { record(.info, "\(action.rawValue) Monado succeeded.") }
                await refreshStatus(explicitQuery: action == .query)
            } catch {
                if case LaunchdServiceError.stopTimedOut = error { offerForceStop = true }
                record(.error, "\(action.rawValue) Monado failed: \(error.localizedDescription)")
                self.error = UserFacingError("\(action.rawValue) Monado failed", error)
                await refreshStatus()
            }
        }
    }

    func applyMonadoPreset(_ preset: MonadoServicePresets.Preset, simulation: MonadoServicePresets.Simulation) async {
        guard busyAction == nil else { return }
        busyAction = .applyMonadoPreset
        defer { busyAction = nil }
        let presets = MonadoServicePresets(context: context)
        do {
            lastBackup = try await presets.apply(preset, simulation: simulation)
            record(.info, "Applied the \(preset.title) Monado service preset.")
        } catch { self.error = UserFacingError("Could not apply the Monado preset", error) }
        await refreshStatus()
    }

    // MARK: Monado settings

    var monadoSettingsStore: MonadoSettingsStore? {
        guard let agent = monado?.installation.agentPlistURL else { return nil }
        let backups = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appending(path: "Threshold XR/Backups/LaunchAgents")
        return MonadoSettingsStore(agentURL: agent, backupDirectory: backups)
    }

    private func loadMonadoSettings(status: MonadoStatus) {
        guard let store = monadoSettingsStore else { return }
        do {
            monadoSettings = try store.read(
                loadedEnvironment: status.job?.isLoaded == true ? status.job?.environment : nil,
                serviceExecutable: status.installation.serviceExecutable
            )
            monadoSettingsError = nil
        } catch {
            monadoSettings = []
            monadoSettingsError = error.localizedDescription
        }
    }

    /// The headset the pages describe.
    var headsetModel: HeadsetModel { monado?.headsetModel ?? .assumed }

    // MARK: Headsets over Wi-Fi

    private static let wirelessHeadsetsID = "monado.wirelessHeadsets"

    /// Hidden where the installed components can't do it, unless it is on and has to be turned off.
    var offersWiFi: Bool {
        monadoSettings.contains { $0.descriptor.id == "monado.wireless" && ($0.recognisedByInstalledService != false || $0.isSet) }
    }

    var wirelessHeadsets: WirelessHeadsets { WirelessHeadsets(savedSetting(Self.wirelessHeadsetsID)?.text) }

    /// Headsets that tried to connect and may not yet.
    var askingWirelessHeadsets: [String] {
        let allowed = wirelessHeadsets
        return (monado?.wireless?.asking ?? []).filter { !allowed.allows($0) }
    }

    func allowWirelessHeadset(_ name: String) async {
        var headsets = wirelessHeadsets
        headsets.allow(name)
        await saveWirelessHeadsets(headsets)
    }

    func removeWirelessHeadset(_ entry: String) async {
        var headsets = wirelessHeadsets
        headsets.remove(entry)
        await saveWirelessHeadsets(headsets)
    }

    /// The service reads the list when it starts. It starts again at once, unless a game would lose its connection.
    private func saveWirelessHeadsets(_ headsets: WirelessHeadsets) async {
        guard headsets != wirelessHeadsets, busyAction == nil else { return }
        let wasRunning = monado?.isServiceRunning == true
        let inUse = wasRunning && monado?.connectedClientEstimate != 0
        monadoSettingDrafts[Self.wirelessHeadsetsID] = nil
        let value = headsets.entries.isEmpty ? nil : SettingValue.text(headsets.text)
        guard await saveMonadoSettings([Self.wirelessHeadsetsID: value], reload: !inUse) else { return }
        if wasRunning, !inUse { perform(.start) }
    }

    private func savedSetting(_ id: String) -> SettingValue? {
        monadoSettings.first { $0.descriptor.id == id }?.effectiveValue
    }

    /// The value a control shows: the unsaved change, else the saved one, else Monado's default.
    func shownSetting(_ id: String) -> SettingValue? {
        switch monadoSettingDrafts[id] {
        case let .set(value): value
        case .reset: SettingsCatalog.descriptor(id: id)?.defaultValue
        case nil: savedSetting(id)
        }
    }

    /// The settings to list in a group, with only the refresh rates this headset has.
    func settings(page: SettingPage, group: String) -> [MonadoSettingValue] {
        monadoSettings.filter { shows($0.descriptor) && $0.descriptor.page == page && $0.descriptor.group == group }
            .map { value in
                guard value.descriptor.id == "monado.refreshRate", case let .choice(choices) = value.descriptor.type else { return value }
                var value = value
                value.descriptor.type = .choice(choices.filter {
                    $0.value == .integer(0) || $0.value == value.value || headsetModel.refreshRates.contains($0.value.integer ?? 0)
                })
                return value
            }
    }

    func settingSwitches(page: SettingPage, group: String) -> [SettingSwitch] {
        guard page == .headset, !monadoSettings.isEmpty else { return [] }
        return SettingsCatalog.switches.filter { $0.group == group && headsetModel.has($0.feature) }
    }

    /// The page's groups that have something to show, in the catalogue's order.
    func settingGroups(page: SettingPage) -> [String] {
        monadoSettings.map(\.descriptor).filter { shows($0) && $0.page == page }
            .reduce(into: []) { if !$0.contains($1.group) { $0.append($1.group) } }
    }

    private func shows(_ descriptor: SettingDescriptor) -> Bool {
        (showAdvancedSettings || !descriptor.isAdvanced) && (showDeveloperOptions || !descriptor.isDeveloper)
            && headsetModel.has(descriptor.feature)
    }

    /// Whether the installed service has every part of the switch.
    func supports(_ item: SettingSwitch) -> Bool {
        !monadoSettings.contains { item.on.keys.contains($0.descriptor.id) && $0.recognisedByInstalledService == false }
    }

    /// Stages a switch, leaving parts that already have the value alone.
    func stage(_ item: SettingSwitch, on: Bool) {
        for (id, value) in on ? item.on : item.off {
            monadoSettingDrafts[id] = savedSetting(id) == value ? nil : .set(value)
        }
    }

    /// Why a setting can't be changed yet.
    func blockedReason(for id: String) -> String? {
        guard id == "monado.playArea", shownSetting(id) != .bool(true) else { return nil }
        let cameras = ["monado.psvr2CameraStreams", "monado.wsiPassthrough"]
        return cameras.allSatisfy { shownSetting($0) == .bool(true) } ? nil : "Turn on Passthrough first."
    }

    /// Unsaved changes as the user sees them: a switch counts once, however many settings it changes.
    var draftCount: Int {
        var remaining = Set(monadoSettingDrafts.keys)
        var count = 0
        for item in SettingsCatalog.switches where !remaining.isDisjoint(with: item.on.keys) {
            remaining.subtract(item.on.keys)
            count += 1
        }
        return count + remaining.count
    }

    var monadoDraftValidationProblem: String? {
        for (id, change) in monadoSettingDrafts {
            guard case let .set(value) = change, let descriptor = SettingsCatalog.descriptor(id: id) else { continue }
            if let problem = descriptor.validate(value) { return problem }
        }
        return nil
    }

    func saveMonadoSettingDrafts(autoReload: Bool) async -> Bool {
        let changes = monadoSettingDrafts.mapValues { change -> SettingValue? in
            if case let .set(value) = change { return value }
            return nil
        }
        guard await saveMonadoSettings(changes, reload: autoReload) else { return false }
        monadoSettingDrafts.removeAll()
        return true
    }

    /// Writes staged Monado setting changes to the LaunchAgent (with a backup), and optionally reloads.
    func saveMonadoSettings(_ changes: [String: SettingValue?], reload: Bool = false) async -> Bool {
        guard let store = monadoSettingsStore, !changes.isEmpty, !isSwitchingStack else { return false }
        do {
            let backup = try store.write(changes)
            lastBackup = backup
            let names = changes.keys.compactMap { SettingsCatalog.descriptor(id: $0)?.title }.sorted().joined(separator: ", ")
            record(.info, "Saved Monado settings (\(names)). Previous LaunchAgent backed up to \(backup.path).")
            if reload {
                try await controller.reload()
                record(.info, "Reloaded Monado to apply updated settings.")
            } else if let change = changes["monado.brightness"] {
                await showBrightnessNow(change?.decimal ?? SettingsCatalog.descriptor(id: "monado.brightness")?.defaultValue?.decimal ?? 1)
            }
            await refreshStatus()
            return true
        } catch {
            record(.error, "Saving Monado settings failed: \(error.localizedDescription)")
            self.error = UserFacingError("Could not save Monado settings", error)
            await refreshStatus()
            return false
        }
    }

    /// The brightness was changed in the headset during this run of the service, which still has the old
    /// saved value and would use it again after the game until it reloads.
    private(set) var brightnessShownNow = false

    /// The saved value applies when the service reloads; this changes the headset in use too.
    private func showBrightnessNow(_ brightness: Double) async {
        do {
            if try await controller.applyBrightness(brightness) {
                brightnessShownNow = true
                record(.info, "Changed the headset's brightness.")
            }
        } catch {
            record(.warning, "The new brightness is saved, but could not be shown now: \(error.localizedDescription)")
        }
    }

    // MARK: Direct launch

    /// Threshold Home's catalog and threshold-runtime's applications, as launch targets.
    var launchTargets: [LaunchTarget] { applications.targets }

    /// Whether to list this source. Mac games are optional, so they are not
    /// mentioned without the native games package.
    func showsApplications(from source: ApplicationCatalog.Source) -> Bool {
        source != .native || components.contains { $0.id == .nativeXR && $0.state != .notFound }
    }

    func launch(_ target: LaunchTarget) {
        Task {
            let revision = stackRevision
            guard !isSwitchingStack else { return }
            // Use fresh status for the preflight and the connection baseline.
            await refreshStatus()
            guard !isSwitchingStack, revision == stackRevision else { return }
            var current = applications.targets.first { $0.id == target.id } ?? target
            current.playMode = target.playMode
            do {
                let resolved = try await current.resolvedForLaunch(context: context)
                guard !isSwitchingStack, revision == stackRevision else { return }
                try await launches.launch(resolved, monado: monado)
                record(.info, "Launched \(resolved.title) directly (\(resolved.url.path)).")
            } catch {
                record(.error, "Launching \(target.title) failed: \(error.localizedDescription)")
                self.error = UserFacingError("Could not launch \(target.title)", error)
            }
        }
    }

    func stopLaunch(_ record: LaunchRecord) {
        self.record(.info, "Stopping \(record.title).")
        launches.stop(record.id)
    }

    private func noteLaunchChange(_ launch: LaunchRecord) {
        let previous = lastLaunchPhases[launch.id]
        guard previous != launch.phase else { return }
        lastLaunchPhases[launch.id] = launch.phase
        switch launch.phase {
        case .connected:
            record(.info, "\(launch.title) connected to Monado.")
        case .presenting:
            record(.info, "\(launch.title) is presenting in the headset\(launch.clientName.map { " (client \"\($0)\")" } ?? "").")
        case .exited:
            record(.info, "\(launch.title) \(launch.stopRequested ? "stopped" : "exited") (\(launch.exit?.description ?? "no status")).")
        case .crashed:
            let report = launch.crashReport.map { " Crash report: \($0.path)." } ?? ""
            record(.error, "\(launch.title) crashed (\(launch.exit?.description ?? "no status")).\(report)")
        case let .failed(message):
            record(.error, "\(launch.title) failed: \(message)")
        default:
            break
        }
    }

    // MARK: Paths and launching

    func setOverride(_ path: String?, for id: ComponentID) {
        preferences.setPathOverride(path, for: id)
        record(.info, path.map { "Detection path for \(id.displayName) set to \($0)." } ?? "Detection path override for \(id.displayName) cleared.")
        preferencesChanged()
    }

    func registerExternalComponent(_ id: ComponentID) {
        guard let detected = components.first(where: { $0.id == id }),
              let registration = ExternalComponentRegistration(detected: detected, context: context) else {
            error = UserFacingError("Could not register component", message: "Detect the component again and check its location.")
            return
        }
        let others = externalComponentRegistrations.filter { $0.id != registration.id }
        saveExternalComponentRegistrations(others + [registration])
    }

    func forgetExternalComponent(_ registration: ExternalComponentRegistration) {
        saveExternalComponentRegistrations(externalComponentRegistrations.filter { $0.id != registration.id })
    }

    private func saveExternalComponentRegistrations(_ registrations: [ExternalComponentRegistration]) {
        do {
            try preferences.setExternalComponentRegistrations(registrations)
            externalComponentRegistrations = registrations
        } catch {
            self.error = UserFacingError("Could not save external component registrations", error)
        }
    }

    func reveal(_ path: String) {
        let url = URL(fileURLWithPath: path)
        if FileManager.default.fileExists(atPath: path) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else {
            NSWorkspace.shared.activateFileViewerSelecting([url.deletingLastPathComponent()])
        }
    }

    func open(_ path: String) {
        NSWorkspace.shared.open(URL(fileURLWithPath: path))
    }

    /// Opens Threshold Home (SwiftXR Shell). It connects to Monado as an
    /// ordinary client, so launchd starts the service on demand if needed.
    // MARK: Threshold Home

    /// Threshold Home's latest status while it runs (nil when it is not running).
    var homeStatus: HomeStatus?
    var homeBusy: HomeTransition?
    enum HomeTransition: String { case starting = "Starting", stopping = "Stopping" }

    @ObservationIgnored private lazy var homeClient: HomeControlClient = {
        let client = HomeControlClient()
        client.onStatus = { [weak self] status in
            MainActor.assumeIsolated {
                guard let self else { return }
                if self.homeStatus == nil { self.record(.info, "Connected to Threshold Home (pid \(status.pid)).") }
                self.homeStatus = status
                if self.homeBusy == .starting { self.homeBusy = nil }
            }
        }
        client.onDisconnect = { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                if self.homeStatus != nil { self.record(.info, "Threshold Home stopped.") }
                self.homeStatus = nil
                if self.homeBusy == .stopping { self.homeBusy = nil }
            }
        }
        return client
    }()

    /// Connects to a running Home; cheap enough to call on every refresh.
    func connectToHomeIfRunning() {
        if !homeClient.isConnected { homeClient.connect() }
    }

    /// The Home app to launch: the helper inside Threshold XR.app, else a
    /// separately installed SwiftXR Shell (development builds).
    var homeApplicationURL: URL? {
        let embedded = Bundle.main.bundleURL.appending(path: "Contents/Helpers/Threshold Home.app")
        if FileManager.default.fileExists(atPath: embedded.path) { return embedded }
        guard let home = components.first(where: { $0.id == .thresholdHome }),
              let app = home.artifacts.first(where: { $0.kind == .bundle && $0.exists }) else { return nil }
        return URL(fileURLWithPath: app.path)
    }

    var thresholdHomeAvailable: Bool { homeApplicationURL != nil }

    func launchThresholdHome() {
        guard !isSwitchingStack, homeStatus == nil, homeBusy == nil else { return }
        guard let url = homeApplicationURL else {
            error = UserFacingError("Threshold Home was not found",
                                    message: "This copy of Threshold XR has no Threshold Home helper, and no SwiftXR Shell is installed.",
                                    suggestion: "Build the app with scripts/make-app.zsh, which includes Threshold Home.")
            return
        }
        homeBusy = .starting
        Task {
            // A switch can begin while launchctl is reading the session environment.
            let revision = stackRevision
            let registration = await controller.currentRegistration()
            guard homeBusy == .starting, homeStatus == nil else { return }
            guard !isSwitchingStack, revision == stackRevision else {
                homeBusy = nil
                return
            }
            openThresholdHome(at: url, registration: registration)
        }
    }

    private func openThresholdHome(at url: URL, registration: OpenXRRegistration) {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.environment = registration.launchEnvironment
        configuration.activates = true
        // A separately installed Shell runs headless too; its status shows here.
        configuration.arguments = ["--managed"]
        NSWorkspace.shared.openApplication(at: url, configuration: configuration) { [weak self] _, error in
            Task { @MainActor in
                guard let self else { return }
                if let error {
                    self.homeBusy = nil
                    self.record(.error, "Starting Threshold Home failed: \(error.localizedDescription)")
                    self.error = UserFacingError("Could not start Threshold Home", error)
                    return
                }
                self.record(.info, "Started Threshold Home from \(url.path).")
                // Home serves its control channel once it has launched.
                for _ in 0..<40 where self.homeStatus == nil {
                    self.connectToHomeIfRunning()
                    try? await Task.sleep(for: .milliseconds(250))
                }
                if self.homeBusy == .starting { self.homeBusy = nil }
            }
        }
    }

    /// Asks Home to quit cleanly, then forces it only if it does not.
    func stopThresholdHome() {
        guard let status = homeStatus, homeBusy == nil else { return }
        homeBusy = .stopping
        homeClient.send(.quit)
        let pid = status.pid
        Task {
            for _ in 0..<32 where homeStatus != nil {
                try? await Task.sleep(for: .milliseconds(250))
            }
            if homeStatus != nil, let app = NSRunningApplication(processIdentifier: pid) {
                record(.warning, "Threshold Home did not quit; forcing it to stop.")
                app.forceTerminate()
            }
            homeBusy = nil
        }
    }

    /// Stops Home and starts it again, e.g. after granting a permission.
    func restartThresholdHome() {
        guard !isSwitchingStack, homeBusy == nil, let status = homeStatus else { return }
        let previous = NSRunningApplication(processIdentifier: status.pid)
        stopThresholdHome()
        Task {
            // The control socket can close before Launch Services sees the process exit.
            for _ in 0..<60 where homeStatus != nil || homeBusy != nil || previous?.isTerminated == false {
                try? await Task.sleep(for: .milliseconds(250))
            }
            guard previous?.isTerminated != false else {
                record(.warning, "Threshold Home is still exiting. Try starting it again.")
                return
            }
            launchThresholdHome()
        }
    }

    func sendToHome(_ command: HomeCommand) {
        guard homeClient.send(command) else {
            record(.warning, "Threshold Home is not running.")
            return
        }
    }

    func openVideoInHome(_ url: URL) -> Bool {
        guard homeStatus?.canSwitchModes == true, homeClient.openVideo(url) else {
            record(.warning, "Threshold Home could not open the video.")
            return false
        }
        return true
    }

    // MARK: Play Area & Calibration actions

    func refreshCalibrationState(from status: MonadoStatus) {
        let installation = status.installation
        let env = installation.agent?.environment ?? [:]
        playAreaPrerequisites = PlayAreaPrerequisites.evaluate(environment: env)
        calibrationCapabilities = CalibrationCapabilities.inspect(installation: installation)
        eyeSetupExecutable = EyeSetup.executable(in: installation)
        supportsLiveGazeFit = eyeSetupExecutable.map(EyeSetup.supportsLiveGazeFit) ?? false
        eyeCalibrationModified = FileProbe.modificationDate(EyeSetup.calibrationURL(context: context))
        let playAreaURL = SavedPlayArea.fileURL(installation: installation, context: context)
        savedPlayArea = SavedPlayArea.load(from: playAreaURL)
        controllerCalibration = .current(installation: installation, context: context)
        defaultNominalSenseCalibration = PlayAreaCalibration.defaultNominalCalibrationURL(
            installation: installation,
            context: context
        )
    }

    func enablePlayAreaPrerequisites(temporary: Bool = false) async {
        var changes = playAreaPrerequisites.missingSettingChanges
        if !temporary {
            changes["monado.systemPassthrough"] = .bool(true)
        }
        guard !changes.isEmpty else { return }
        let prior = monado?.installation.agent?.environment ?? [:]
        var restore: [String: SettingValue?] = [:]
        if temporary {
            for id in changes.keys {
                if let descriptor = SettingsCatalog.descriptor(id: id),
                   let variable = descriptor.environmentVariable,
                   let previous = prior[variable],
                   let decoded = descriptor.decodeFromEnvironment(previous) {
                    restore[id] = decoded
                } else {
                    restore[id] = .some(nil) // plain nil would drop the entry, leaving the cameras on
                }
            }
        }
        calibrationError = nil
        showsPlayAreaFeedback = true
        calibrationMessage = temporary
            ? "Enabling headset cameras temporarily for setup and reloading Monado…"
            : "Enabling passthrough and play-area support and reloading Monado…"
        let ok = await saveMonadoSettings(changes, reload: true)
        if ok {
            temporaryPlayAreaRestoreChanges = temporary ? restore : nil
            calibrationMessage = temporary
                ? "Cameras enabled temporarily for setup. Turn them off when finished."
                : "Passthrough and play-area support enabled."
            record(.info, temporary
                   ? "Enabled headset cameras temporarily for play-area setup."
                   : "Enabled passthrough and play-area support in Monado.")
        } else {
            calibrationMessage = nil
        }
    }

    func restoreTemporaryPlayAreaCameras() async {
        guard let restore = temporaryPlayAreaRestoreChanges else { return }
        calibrationError = nil
        showsPlayAreaFeedback = true
        calibrationMessage = "Turning headset cameras back off and reloading Monado…"
        let ok = await saveMonadoSettings(restore, reload: true)
        if ok {
            temporaryPlayAreaRestoreChanges = nil
            calibrationMessage = "Headset cameras turned back off."
            record(.info, "Restored previous camera and passthrough settings after play-area setup.")
        } else {
            calibrationMessage = nil
        }
    }

    func keepTemporaryPlayAreaCameras() async {
        temporaryPlayAreaRestoreChanges = nil
        let ok = await saveMonadoSettings(["monado.systemPassthrough": .bool(true)], reload: true)
        if ok {
            calibrationMessage = "Passthrough and play-area boundary kept enabled."
            record(.info, "Kept passthrough and function-button passthrough enabled after setup.")
        }
    }

    func startRoomScanSetup() {
        guard activeCalibrationTask == nil,
              let status = monado,
              let ctl = calibrationCapabilities.monadoCtlURL else { return }
        activeCalibrationTask = .roomScanSetup
        showsPlayAreaFeedback = true
        calibrationCancellationRequested = false
        liveRoomScanProgress = nil
        calibrationError = nil
        calibrationMessage = "Wear the headset and look slowly around the floor and far walls. Check that the grid meets the floor before pressing Cross. Options cancels."

        let installation = status.installation
        let env = PlayAreaCalibration.ipcEnvironment(from: installation)
        let args = calibrationCapabilities.supportsJSON ? ["--json", "--room-scan", "setup"] : ["--room-scan", "setup"]
        let savedURL = SavedPlayArea.fileURL(installation: installation, context: context)
        let previousModification = SavedPlayArea.load(from: savedURL)?.modified

        Task {
            defer {
                activeCalibrationSession = nil
                activeCalibrationTask = nil
                if let current = monado { refreshCalibrationState(from: current) }
            }
            do {
                let session = try StreamingCommandSession(executable: ctl, arguments: args, environment: env)
                activeCalibrationSession = session
                if calibrationCancellationRequested { session.cancel() }
                let decoder = JSONDecoder()
                var outcome: PlayAreaStatusJSON?
                for await line in session.lines {
                    let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard trimmed.hasPrefix("{"), let data = trimmed.data(using: .utf8) else { continue }
                    if let progress = try? decoder.decode(RoomScanProgress.self, from: data) {
                        liveRoomScanProgress = progress
                    } else if let result = try? decoder.decode(PlayAreaStatusJSON.self, from: data) {
                        outcome = result
                    }
                }
                let exitCode = await session.waitForExit()
                let fileChanged = SavedPlayArea.load(from: savedURL)?.modified.map { $0 != previousModification } == true
                if exitCode == 0 && (outcome?.confirmed ?? fileChanged) {
                    calibrationMessage = "Play area and floor saved."
                    record(.info, "Saved play area and STAGE floor from live room scan.")
                } else if outcome?.cancelled == true || exitCode == 130 || session.wasCancelled {
                    calibrationMessage = "Room scan cancelled."
                } else {
                    let detail = session.standardError
                    calibrationError = detail.isEmpty ? "Room scan closed without saving a play area." : detail
                    calibrationMessage = nil
                }
            } catch {
                calibrationError = error.localizedDescription
                calibrationMessage = nil
            }
        }
    }

    func startPlayAreaEditor(reviewOnly: Bool) {
        guard activeCalibrationTask == nil,
              let status = monado,
              let ctl = calibrationCapabilities.monadoCtlURL else { return }
        activeCalibrationTask = reviewOnly ? .reviewBoundary : .drawBoundary
        showsPlayAreaFeedback = true
        calibrationCancellationRequested = false
        calibrationError = nil
        calibrationMessage = reviewOnly
            ? "Showing your saved boundary in passthrough. Press Cross to confirm or Options to close."
            : "In passthrough, aim the right Sense controller at the floor. Trigger adds a corner, Circle undoes, Cross confirms, Options cancels."

        let installation = status.installation
        let env = PlayAreaCalibration.ipcEnvironment(from: installation)
        let action = reviewOnly ? "review-live" : "setup"
        let args = calibrationCapabilities.supportsJSON ? ["--json", "--play-area", action] : ["--play-area", action]
        let savedURL = SavedPlayArea.fileURL(installation: installation, context: context)
        let previousModification = SavedPlayArea.load(from: savedURL)?.modified

        Task {
            defer {
                activeCalibrationSession = nil
                activeCalibrationTask = nil
                if let current = monado { refreshCalibrationState(from: current) }
            }
            do {
                let session = try StreamingCommandSession(executable: ctl, arguments: args, environment: env)
                activeCalibrationSession = session
                if calibrationCancellationRequested { session.cancel() }
                var lastOutput = ""
                for await line in session.lines {
                    let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty { lastOutput = trimmed }
                }
                let exitCode = await session.waitForExit()
                let result = PlayAreaCalibration.decodeLastJSON(PlayAreaStatusJSON.self, from: lastOutput)
                let saved = SavedPlayArea.load(from: savedURL)
                let fileChanged = saved?.modified.map { $0 != previousModification } == true
                let confirmed = result?.cancelled == nil ? fileChanged : result?.confirmed == true
                if exitCode == 0 && confirmed {
                    let points = result?.points ?? saved?.points.count ?? 0
                    calibrationMessage = "Saved \(points)-point play area."
                    record(.info, "Saved \(points)-point play area.")
                } else if result?.cancelled == true || exitCode == 130 || session.wasCancelled {
                    calibrationMessage = "Play-area setup cancelled."
                } else if exitCode == 0 || result?.confirmed == false {
                    calibrationMessage = "Play-area editor closed without saving."
                } else {
                    let detail = session.standardError.isEmpty ? lastOutput : session.standardError
                    calibrationError = detail.isEmpty ? "Play-area command failed." : detail
                    calibrationMessage = nil
                }
            } catch {
                calibrationError = error.localizedDescription
                calibrationMessage = nil
            }
        }
    }

    func startSenseCalibration(nominalURL: URL) {
        guard activeCalibrationTask == nil,
              let status = monado,
              let ctl = calibrationCapabilities.monadoCtlURL,
              let solver = calibrationCapabilities.senseCalibrateURL else { return }
        activeCalibrationTask = .senseCapture
        showsPlayAreaFeedback = false
        calibrationCancellationRequested = false
        liveSenseCalProgress = nil
        lastSenseCalReport = nil
        lastSenseCalOutputURL = nil
        calibrationError = nil
        calibrationMessage = "Wave both controllers slowly in front of all four headset cameras until every bar is full."

        let installation = status.installation
        let env = PlayAreaCalibration.ipcEnvironment(from: installation)
        let args = calibrationCapabilities.supportsJSON ? ["--json", "--sense-cal", "capture"] : ["--sense-cal", "capture"]
        let headsetSerial: String? = {
            if case let .succeeded(snapshot) = status.runtimeQuery {
                return snapshot.headDevice?.serial
            }
            return nil
        }()

        Task {
            defer {
                activeCalibrationSession = nil
                activeCalibrationTask = nil
            }
            do {
                let session = try StreamingCommandSession(executable: ctl, arguments: args, environment: env)
                activeCalibrationSession = session
                if calibrationCancellationRequested { session.cancel() }
                let decoder = JSONDecoder()
                for await line in session.lines {
                    let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                    if trimmed.hasPrefix("{"), let data = trimmed.data(using: .utf8),
                       let progress = try? decoder.decode(SenseCalCaptureProgress.self, from: data) {
                        liveSenseCalProgress = progress
                    }
                }
                let exitCode = await session.waitForExit()
                activeCalibrationSession = nil
                if session.wasCancelled || exitCode == 130 {
                    calibrationMessage = "Calibration cancelled."
                    return
                }
                guard exitCode == 0, let captured = liveSenseCalProgress, !captured.path.isEmpty else {
                    let detail = session.standardError
                    calibrationError = detail.isEmpty ? "Sense calibration capture failed." : detail
                    calibrationMessage = nil
                    return
                }

                activeCalibrationTask = .senseSolve
                calibrationMessage = "Working out the calibration…"
                let outputURL = PlayAreaCalibration.calibratedOutputURL(headsetSerial: headsetSerial, context: context)
                let report = try await PlayAreaCalibration.runSenseCalibrate(
                    tool: solver,
                    nominalCalibration: nominalURL,
                    observations: URL(fileURLWithPath: captured.path),
                    output: outputURL,
                    headsetSerial: headsetSerial
                )
                lastSenseCalReport = report
                if report.runtimeUsable {
                    lastSenseCalOutputURL = outputURL
                    calibrationMessage = String(
                        format: "Calibration succeeded (RMS %.2f → %.2f px, p95 %.2f px). Choose Use This Calibration to start using it.",
                        report.initialRMSPx ?? 0,
                        report.finalRMSPx ?? 0,
                        report.finalP95Px ?? 0
                    )
                    record(.info, "Solved PS VR2 Sense 6DoF calibration to \(outputURL.path).")
                } else {
                    calibrationError = "The calibration was not precise enough to use. Try again, moving the controllers slowly in front of all four cameras."
                    calibrationMessage = nil
                }
            } catch {
                calibrationError = error.localizedDescription
                calibrationMessage = nil
            }
        }
    }

    func applySolvedSenseCalibration() async {
        guard let outputURL = lastSenseCalOutputURL else { return }
        calibrationError = nil
        showsPlayAreaFeedback = false
        calibrationMessage = "Saving the calibration and reloading the VR service…"
        let ok = await saveMonadoSettings([
            "monado.sense6DoF": .bool(true),
            "monado.sense6DoFCalibration": .text(outputURL.path),
        ], reload: true)
        if ok {
            calibrationMessage = "The controllers now use your calibration."
            record(.info, "Applied Sense 6DoF calibration at \(outputURL.path).")
        } else {
            calibrationMessage = nil
        }
    }

    func startEyeSetup(_ mode: EyeSetupMode) {
        guard activeCalibrationTask == nil, busyAction == nil,
              let installation = monado?.installation, let executable = eyeSetupExecutable else { return }
        eyeSetupStatus = nil
        eyeSetupMessage = nil
        eyeSetupError = EyeSetup.unavailableReason(for: mode, installation: installation)
        guard eyeSetupError == nil else { return }

        activeCalibrationTask = .eyeSetup(mode)
        calibrationCancellationRequested = false
        eyeSetupMessage = "Put on your PS VR2 and follow the instructions in the headset."
        let environment = EyeSetup.environment(for: installation)
        Task {
            defer {
                activeCalibrationSession = nil
                activeCalibrationTask = nil
                eyeCalibrationModified = FileProbe.modificationDate(EyeSetup.calibrationURL(context: context))
            }
            do {
                let session = try StreamingCommandSession(
                    executable: executable,
                    arguments: ["--eye-setup", mode.rawValue],
                    environment: environment
                )
                activeCalibrationSession = session
                if calibrationCancellationRequested { session.cancel() }
                let decoder = JSONDecoder()
                for await line in session.lines {
                    guard line.hasPrefix("{"), let data = line.data(using: .utf8),
                          let update = try? decoder.decode(EyeSetupStatus.self, from: data) else { continue }
                    eyeSetupStatus = update
                    eyeSetupMessage = nil
                }
                let exitCode = await session.waitForExit()
                let outcome = eyeSetupStatus?.phase
                eyeSetupStatus = nil
                switch (exitCode, outcome) {
                case (0, .saved):
                    eyeSetupMessage = "Eye calibration saved. Use Check Gaze to see how it tracks."
                    record(.info, "Saved PS VR2 eye calibration.")
                case (0, .done):
                    eyeSetupMessage = mode == .ipd || mode == .ipdLive ? "Lens fit check complete." : "Gaze check complete."
                case (130, _), (_, .cancelled):
                    eyeSetupMessage = "Eye setup cancelled."
                default:
                    if session.wasCancelled {
                        eyeSetupMessage = "Eye setup cancelled."
                    } else {
                        let detail = session.standardError
                        eyeSetupError = detail.split(separator: "\n").last.map(String.init)
                            ?? "Eye setup closed before it finished (exit \(exitCode))."
                        eyeSetupMessage = nil
                    }
                }
            } catch {
                eyeSetupError = error.localizedDescription
                eyeSetupMessage = nil
            }
        }
    }

    func cancelActiveCalibration() {
        calibrationCancellationRequested = true
        activeCalibrationSession?.cancel()
    }

    // MARK: Activity log

    func record(_ level: ActivityEntry.Level, _ message: String) {
        activity.append(ActivityEntry(level: level, message: message))
        if activity.count > 500 { activity.removeFirst(activity.count - 500) }
        switch level {
        case .info: log.info("\(message, privacy: .public)")
        case .warning: log.warning("\(message, privacy: .public)")
        case .error: log.error("\(message, privacy: .public)")
        }
    }

    func abbreviate(_ path: String) -> String {
        PathTools.abbreviate(path, home: context.homeDirectory)
    }
}
