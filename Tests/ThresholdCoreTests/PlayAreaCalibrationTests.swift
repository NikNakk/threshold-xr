import Foundation
import Testing
@testable import ThresholdCore

@Suite("Play area & Sense calibration")
struct PlayAreaCalibrationTests {
    @Test func parsesSavedPlayAreaFile() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "txr-play-area-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let file = dir.appending(path: "play-area-v1.txt")
        let contents = """
        4 -1.62
        -1.0 -1.0
        1.0 -1.0
        1.0 1.0
        -1.0 1.0
        """
        try contents.write(to: file, atomically: true, encoding: .utf8)

        let parsed = SavedPlayArea.load(from: file)
        #expect(parsed != nil)
        #expect(parsed?.points.count == 4)
        #expect(parsed?.floorY == -1.62)
        #expect(parsed?.points.first == SavedPlayArea.Point(x: -1.0, z: -1.0))

        let invalid = dir.appending(path: "bad.txt")
        try "2 -1.5\n0 0\n1 1\n".write(to: invalid, atomically: true, encoding: .utf8)
        #expect(SavedPlayArea.load(from: invalid) == nil)
    }

    @Test func evaluatesPlayAreaPrerequisites() {
        let empty = PlayAreaPrerequisites.evaluate(environment: [:])
        #expect(!empty.isReady)
        #expect(empty.missingSettingChanges.count == 3)

        let partial = PlayAreaPrerequisites.evaluate(environment: [
            "PSVR2_CAMERA_STREAMS": "1",
            "XRT_MACOS_WSI_PASSTHROUGH": "true",
        ])
        #expect(!partial.isReady)
        #expect(partial.missingSettingChanges.keys.sorted() == ["monado.playArea"])

        let ready = PlayAreaPrerequisites.evaluate(environment: [
            "PSVR2_CAMERA_STREAMS": "1",
            "XRT_MACOS_WSI_PASSTHROUGH": "1",
            "XRT_MACOS_PLAY_AREA": "1",
        ])
        #expect(ready.isReady)
        #expect(ready.missingSettingChanges.isEmpty)
    }

    @Test func decodesMonadoCtlJSONPayloads() {
        let scanOutput = """
        {"active":true,"keyframes_fused":3,"triangle_count":42,"has_floor_y":false,"floor_y":0.0000,"candidate_ready":false}
        {"active":true,"keyframes_fused":9,"triangle_count":180,"has_floor_y":true,"floor_y":-1.5820,"candidate_ready":true}
        """
        let scan = PlayAreaCalibration.decodeLastJSON(RoomScanProgress.self, from: scanOutput)
        #expect(scan?.keyframesFused == 9)
        #expect(scan?.triangleCount == 180)
        #expect(scan?.hasFloorY == true)
        #expect(scan?.floorY == -1.582)
        #expect(scan?.candidateReady == true)

        let senseOutput = """
        {"active":true,"frames":14,"observations":[35,32,41,30],"path":"/tmp/obs.jsonl"}
        """
        let sense = PlayAreaCalibration.decodeLastJSON(SenseCalCaptureProgress.self, from: senseOutput)
        #expect(sense?.frames == 14)
        #expect(sense?.observations == [35, 32, 41, 30])
        #expect(sense?.isReadyToSolve == true)

        let statusOutput = """
        {"points":4,"editing":false,"confirmed":true,"has_bounds":true,"bounds_x":1.8000,"bounds_y":1.8000}
        """
        let status = PlayAreaCalibration.decodeLastJSON(PlayAreaStatusJSON.self, from: statusOutput)
        #expect(status?.points == 4)
        #expect(status?.confirmed == true)
        #expect(status?.hasBounds == true)
        #expect(status?.boundsX == 1.8)
    }

    @Test func runsSenseCalibrateAndParsesReport() async throws {
        struct StubRunner: CommandRunning {
            func run(_ executable: String, arguments: [String], timeout: TimeInterval) async throws -> CommandResult {
                #expect(executable.hasSuffix("monado-sense-calibrate"))
                #expect(arguments.contains("--output"))
                #expect(arguments.contains("--headset-serial"))
                return CommandResult(
                    exitCode: 0,
                    standardOutput: #"{"usable_frames":18,"observations_per_camera":[40,38,45,33],"initial_rms_px":6.12,"final_rms_px":0.48,"final_p95_px":0.91,"runtime_usable":true}"#
                )
            }
        }

        let dir = FileManager.default.temporaryDirectory.appending(path: "txr-sense-cal-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }

        let report = try await PlayAreaCalibration.runSenseCalibrate(
            tool: URL(fileURLWithPath: "/usr/local/bin/monado-sense-calibrate"),
            nominalCalibration: dir.appending(path: "nominal.json"),
            observations: dir.appending(path: "obs.jsonl"),
            output: dir.appending(path: "out/cal.json"),
            headsetSerial: "PSVR2-TEST",
            runner: StubRunner()
        )
        #expect(report.runtimeUsable)
        #expect(report.usableFrames == 18)
        #expect(report.finalRMSPx == 0.48)
    }

    @Test func streamingSessionReadsLines() async throws {
        let session = try StreamingCommandSession(
            executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "printf 'first\\nsecond\\n'"],
            environment: [:]
        )
        var collected: [String] = []
        for await line in session.lines {
            collected.append(line)
        }
        let code = await session.waitForExit()
        #expect(code == 0)
        #expect(collected == ["first", "second"])
    }

    @Test func streamingSessionKeepsTheLastLinesOfShortTools() async throws {
        let incomplete = try await withThrowingTaskGroup(of: Bool.self) { group in
            for _ in 0..<300 {
                group.addTask {
                    let session = try StreamingCommandSession(
                        executable: URL(fileURLWithPath: "/bin/sh"),
                        arguments: ["-c", "echo first; echo problem >&2; echo second"],
                        environment: [:]
                    )
                    var collected: [String] = []
                    for await line in session.lines { collected.append(line) }
                    return collected != ["first", "second"] || session.standardError != "problem"
                }
            }
            return try await group.reduce(0) { $0 + ($1 ? 1 : 0) }
        }
        #expect(incomplete == 0)
    }

    @Test func controllerCalibrationIsFoundAsMonadoFindsIt() throws {
        let home = try TemporaryDirectory()
        _ = try makeMonadoInstall(in: home)
        let context = home.context()
        var installation = MonadoInstallation.discover(context: context)
        let prefix = try #require(installation.prefix)
        #expect(ControllerCalibration.current(installation: installation, context: context) == .none)

        let packaged = ControllerCalibration.installedURL(prefix: prefix)
        try FileManager.default.createDirectory(at: packaged.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: packaged)
        #expect(ControllerCalibration.current(installation: installation, context: context) == .starting(packaged))

        try home.write("Library/Application Support/monado/psvr2/calibration.json", "{}")
        guard case .own = ControllerCalibration.current(installation: installation, context: context) else {
            Issue.record("this headset's own calibration comes first"); return
        }

        installation.agent?.environment["PSVR2_SENSE_6DOF_CALIBRATION"] = "/nonexistent/calibration.json"
        let missing = ControllerCalibration.current(installation: installation, context: context)
        #expect(!missing.tracksPosition, "Monado does not fall back when the named file is gone")
    }
}
