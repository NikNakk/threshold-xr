import Darwin
import Foundation

public struct MonadoServicePresets: Sendable {
    public enum Preset: String, CaseIterable, Identifiable, Sendable, Codable {
        case headset, headset120 = "headset-120", simulator, developer
        public var id: Self { self }
        public var title: String {
            switch self {
            case .headset: "Headset"
            case .headset120: "Headset 120 Hz"
            case .simulator: "Simulator"
            case .developer: "Developer"
            }
        }
    }

    public struct Simulation: Sendable {
        public var rotate = false
        public var pitch: Double = 0
        public var yaw: Double = 0
        public var width = 4000
        public var height = 2040
        public var offscreen = false
        public init() {}
    }

    private struct State: Codable {
        var executable: String
        var developer: [String: String]
        var previousPreset: Preset?
        var beforeSimulator: Data?
        var simulatorBytes: Data?
        var forcedOffscreen: Bool?
        var applied: Preset?
        var appliedSettings: [String: String]?
    }

    private static let refresh = "XRT_MACOS_REFRESH_RATE_HZ"
    private static let displayLoss = "XRT_MACOS_EXIT_ON_DISPLAY_LOSS"
    private static let offscreen = "XRT_COMPOSITOR_FORCE_DEBUG_IMAGE"
    private static let simulated = [
        "SIMULATED_DESKTOP", "SIMULATED_DISPLAY_WIDTH", "SIMULATED_DISPLAY_HEIGHT", "XRT_SIMULATED_EYE_GAZE",
        "SIMULATED_ROTATE", "SIMULATED_ROTATE_RATE", "SIMULATED_ROTATE_YAW_DEG", "SIMULATED_ROTATE_PITCH_DEG",
    ]
    private static let managed = Set(simulated + [refresh, displayLoss])

    private let context: DiscoveryContext
    private let service: LaunchdService
    private var plist: URL { context.home("Library/LaunchAgents/\(MonadoInstallation.serviceLabel).plist") }
    private var backups: URL { context.home("Library/Application Support/Threshold XR/Backups/LaunchAgents") }
    private var stateURL: URL { backups.appending(path: "service-presets.json") }

    public init(context: DiscoveryContext, runner: any CommandRunning = ProcessCommandRunner()) {
        self.context = context
        service = LaunchdService(label: MonadoInstallation.serviceLabel, domain: "gui/\(context.userID)", runner: runner)
    }

    public func current() throws -> Preset {
        let agent = try LaunchAgentDefinition.load(from: plist)
        let state = try? JSONDecoder().decode(State.self, from: Data(contentsOf: stateURL))
        return preset(for: agent, state: state)
    }

    public func apply(_ preset: Preset, simulation: Simulation = Simulation()) async throws -> URL? {
        try await change(to: preset, simulation: simulation)
    }

    public func exitSimulator() async throws -> URL? {
        try await change(to: nil, simulation: Simulation())
    }

    private func change(to requested: Preset?, simulation: Simulation) async throws -> URL? {
        let lock = try LocalPackageManager.acquireMutationLock(root: LocalPackageManager.defaultRoot(home: context.homeDirectory))
        defer { LocalPackageManager.releaseMutationLock(lock) }
        guard FileProbe.symlinkDestination(plist) == nil else { throw ReleaseError.invalid("The service LaunchAgent is a symbolic link.") }
        let old = try Data(contentsOf: plist)
        var agent = try LaunchAgentDefinition.decode(old, url: plist)
        guard let executable = agent.program, FileProbe.isExecutableFile(URL(fileURLWithPath: executable)) else {
            throw ReleaseError.invalid("The LaunchAgent needs an installed Monado executable.")
        }
        let saved = FileProbe.exists(stateURL) ? try JSONDecoder().decode(State.self, from: Data(contentsOf: stateURL)) : nil
        var state = saved?.executable == executable ? saved : nil
        let current = preset(for: agent, state: state)
        if state == nil {
            if current == .simulator {
                throw ReleaseError.invalid("The simulator is active without a matching headset backup. Restore that LaunchAgent before using presets.")
            }
            state = State(executable: executable, developer: agent.environment.filter { Self.managed.contains($0.key) })
        }
        guard var state else { return nil }
        if requested == nil && current != .simulator { return nil }
        let target = requested ?? state.previousPreset ?? .headset
        var environment = agent.environment
        for key in Self.simulated { environment.removeValue(forKey: key) }
        environment[Self.displayLoss] = state.developer[Self.displayLoss]
        if state.forcedOffscreen == true, environment[Self.offscreen] == "1", let backup = state.beforeSimulator {
            environment[Self.offscreen] = try LaunchAgentDefinition.decode(backup, url: plist).environment[Self.offscreen]
        }
        state.forcedOffscreen = nil
        let updated: Data
        switch target {
        case .simulator:
            let binary = URL(fileURLWithPath: executable)
            var required = Set(Self.simulated)
            if simulation.offscreen { required.insert(Self.offscreen) }
            guard FileProbe.containsEmbeddedStrings(required, in: binary) == required else {
                throw ReleaseError.invalid("This Monado build does not support the simulator controls.")
            }
            guard simulation.width > 0, simulation.height > 0, simulation.pitch.isFinite, simulation.yaw.isFinite else {
                throw ReleaseError.invalid("Enter a positive simulator size and finite view angles.")
            }
            if current != .simulator {
                state.previousPreset = current
                state.beforeSimulator = old
            }
            let values = ["1", String(simulation.width), String(simulation.height), "1", "1",
                          simulation.rotate ? "1" : "0", String(simulation.yaw), String(simulation.pitch)]
            for (key, value) in zip(Self.simulated, values) { environment[key] = value }
            environment.removeValue(forKey: Self.refresh)
            environment[Self.displayLoss] = "0"
            if simulation.offscreen {
                environment[Self.offscreen] = "1"
                state.forcedOffscreen = true
            }
            agent.environment = environment
            updated = try agent.serialized()
            state.simulatorBytes = updated
        case .headset, .headset120, .developer:
            if requested == nil, let backup = state.beforeSimulator, old == state.simulatorBytes {
                updated = backup
            } else {
                environment[Self.refresh] = target == .headset120 ? "120" : nil
                if target == .developer {
                    for key in Self.managed { environment[key] = state.developer[key] }
                }
                agent.environment = environment
                updated = try agent.serialized()
            }
            state.previousPreset = nil
            state.beforeSimulator = nil
            state.simulatorBytes = nil
        }
        let changed = try LaunchAgentDefinition.decode(updated, url: plist)
        state.applied = target
        state.appliedSettings = changed.environment.filter { Self.managed.contains($0.key) }
        let status = try await service.status()
        if status.isLoaded && status.plistPath != plist.path {
            throw ReleaseError.invalid("Unload the temporary Monado registration before applying a preset.")
        }
        let backup = try LaunchAgentWriter(backupDirectory: backups).write(updated, to: plist)
        do {
            if status.isLoaded { try await service.reload(plist: plist) }
            try JSONEncoder().encode(state).write(to: stateURL, options: .atomic)
        } catch {
            do {
                try old.write(to: plist, options: .atomic)
                if status.isLoaded {
                    try await service.reload(plist: plist)
                    if status.isRunning { try await service.start() }
                }
            } catch let restoration {
                throw ReleaseError.invalid("Preset failed. \(error.localizedDescription) Recovery failed. \(restoration.localizedDescription) Backup at \(backup.path).")
            }
            throw error
        }
        return backup
    }

    private func preset(for agent: LaunchAgentDefinition, state: State?) -> Preset {
        let environment = agent.environment
        if let state, state.executable == agent.program, let applied = state.applied,
           state.appliedSettings == environment.filter({ Self.managed.contains($0.key) }) { return applied }
        if environment["SIMULATED_DESKTOP"] == "1" { return .simulator }
        if environment[Self.refresh] == "120" { return .headset120 }
        if environment[Self.refresh] != nil { return .developer }
        return .headset
    }
}
