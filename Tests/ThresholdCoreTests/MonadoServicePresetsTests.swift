import Foundation
import Testing
@testable import ThresholdCore

struct MonadoServicePresetsTests {
    @Test(arguments: [false, true]) func simulatorOffRestoresOriginalAgentBytes(offscreen: Bool) async throws {
        let home = try TemporaryDirectory()
        let agent = try makeMonadoInstall(in: home, environment: ["XRT_CUSTOM": "keep"])
        let binary = home.url.appending(path: ".local/monado-test/bin/monado-service")
        let simulatorStrings = [
            "SIMULATED_DESKTOP", "SIMULATED_DISPLAY_WIDTH", "SIMULATED_DISPLAY_HEIGHT",
            "XRT_SIMULATED_EYE_GAZE", "SIMULATED_ROTATE", "SIMULATED_ROTATE_RATE",
            "SIMULATED_ROTATE_YAW_DEG", "SIMULATED_ROTATE_PITCH_DEG", "XRT_COMPOSITOR_FORCE_DEBUG_IMAGE",
        ]
        let handle = try FileHandle(forWritingTo: binary)
        _ = try handle.seekToEnd()
        try handle.write(contentsOf: Data((simulatorStrings.joined(separator: "\0") + "\0").utf8))
        try handle.close()
        let old = try Data(contentsOf: agent)
        let runner = FakeRunner { _ in .init(exitCode: 113) }
        let store = MonadoServicePresets(context: home.context(), runner: runner)
        var simulation = MonadoServicePresets.Simulation()
        simulation.rotate = true
        simulation.pitch = -35
        simulation.offscreen = offscreen
        let backup = try #require(try await store.apply(.simulator, simulation: simulation))
        #expect(try Data(contentsOf: backup) == old)
        #expect(try store.current() == .simulator)
        let environment = try LaunchAgentDefinition.load(from: agent).environment
        #expect(environment["XRT_CUSTOM"] == "keep")
        #expect(environment["SIMULATED_ROTATE_PITCH_DEG"] == "-35.0")
        #expect(environment["XRT_COMPOSITOR_FORCE_DEBUG_IMAGE"] == (offscreen ? "1" : nil))
        _ = try await store.exitSimulator()
        #expect(try Data(contentsOf: agent) == old)
        #expect(try store.current() == .headset)
        #expect(runner.recorded.allSatisfy { $0.first == "print" })
        _ = try await store.apply(.headset120)
        #expect(try store.current() == .headset120)
        _ = try await store.apply(.developer)
        #expect(try store.current() == .developer)
    }
}
