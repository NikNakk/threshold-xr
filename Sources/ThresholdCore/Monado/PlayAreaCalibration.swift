import Foundation

/// A saved play-area polygon read passively from Monado's `play-area-v1.txt`.
public struct SavedPlayArea: Sendable, Equatable {
    public struct Point: Sendable, Equatable {
        public var x: Double
        public var z: Double

        public init(x: Double, z: Double) {
            self.x = x
            self.z = z
        }
    }

    public var url: URL
    public var floorY: Double
    public var points: [Point]
    public var modified: Date?

    public init(url: URL, floorY: Double, points: [Point], modified: Date? = nil) {
        self.url = url
        self.floorY = floorY
        self.points = points
        self.modified = modified
    }

    /// Default path Monado uses on macOS (`u_file_get_config_dir`), respecting
    /// `XRT_MACOS_PLAY_AREA_FILE` when set in the service LaunchAgent.
    public static func fileURL(installation: MonadoInstallation, context: DiscoveryContext) -> URL {
        if let override = installation.agent?.environment["XRT_MACOS_PLAY_AREA_FILE"], !override.isEmpty {
            return URL(fileURLWithPath: override)
        }
        return context.home("Library/Application Support/monado/play-area-v1.txt")
    }

    /// Reads and parses `play-area-v1.txt` without connecting to Monado.
    public static func load(from url: URL) -> SavedPlayArea? {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        let tokens = text.split(whereSeparator: \.isWhitespace)
        guard tokens.count >= 2,
              let count = Int(tokens[0]),
              count >= 3, count <= 32,
              let floorY = Double(tokens[1]),
              floorY.isFinite,
              tokens.count == 2 + count * 2 else { return nil }
        var points: [Point] = []
        points.reserveCapacity(count)
        for i in 0..<count {
            guard let x = Double(tokens[2 + i * 2]), x.isFinite,
                  let z = Double(tokens[3 + i * 2]), z.isFinite else { return nil }
            points.append(Point(x: x, z: z))
        }
        return SavedPlayArea(url: url, floorY: floorY, points: points, modified: FileProbe.modificationDate(url))
    }
}

/// Checks whether the Monado LaunchAgent has the passthrough + play-area flags enabled.
public struct PlayAreaPrerequisites: Sendable, Equatable {
    public var cameraStreams: Bool
    public var wsiPassthrough: Bool
    public var playArea: Bool

    public init(cameraStreams: Bool = false, wsiPassthrough: Bool = false, playArea: Bool = false) {
        self.cameraStreams = cameraStreams
        self.wsiPassthrough = wsiPassthrough
        self.playArea = playArea
    }

    public var isReady: Bool { cameraStreams && wsiPassthrough && playArea }

    public var missingSettingChanges: [String: SettingValue?] {
        var changes: [String: SettingValue?] = [:]
        if !cameraStreams { changes["monado.psvr2CameraStreams"] = .bool(true) }
        if !wsiPassthrough { changes["monado.wsiPassthrough"] = .bool(true) }
        if !playArea { changes["monado.playArea"] = .bool(true) }
        return changes
    }

    public static func evaluate(environment: [String: String]) -> PlayAreaPrerequisites {
        func isEnabled(_ key: String) -> Bool {
            guard let value = environment[key]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else {
                return false
            }
            return ["1", "true", "yes", "on", "y"].contains(value)
        }
        return PlayAreaPrerequisites(
            cameraStreams: isEnabled("PSVR2_CAMERA_STREAMS"),
            wsiPassthrough: isEnabled("XRT_MACOS_WSI_PASSTHROUGH"),
            playArea: isEnabled("XRT_MACOS_PLAY_AREA")
        )
    }
}

/// The calibration Monado would track the Sense controllers with, found as
/// Monado's `psvr2_sense_tracking_find_calibration` finds it.
public enum ControllerCalibration: Sendable, Equatable {
    /// Solved for this headset.
    case own(URL)
    /// Named in Monado's settings, from somewhere else.
    case chosen(URL)
    /// The one that comes with Monado, measured on another headset.
    case starting(URL)
    /// Named in Monado's settings, but the file is gone.
    case missing(URL)
    /// Games know which way the controllers point, but not where they are.
    case none

    public var url: URL? {
        switch self {
        case let .own(url), let .chosen(url), let .starting(url), let .missing(url): url
        case .none: nil
        }
    }

    /// Whether games can tell where the controllers are.
    public var tracksPosition: Bool {
        switch self {
        case .own, .chosen, .starting: true
        case .missing, .none: false
        }
    }

    public static func installedURL(prefix: URL) -> URL {
        prefix.appending(path: "share/monado/psvr2/sense_nominal_calibration.json")
    }

    public static func current(installation: MonadoInstallation, context: DiscoveryContext) -> ControllerCalibration {
        if let path = installation.agent?.environment["PSVR2_SENSE_6DOF_CALIBRATION"], !path.isEmpty {
            let url = URL(fileURLWithPath: path)
            guard FileProbe.exists(url) else { return .missing(url) }
            return url.path.hasPrefix(context.support("Calibrations").path + "/") ? .own(url) : .chosen(url)
        }
        let folder = context.home("Library/Application Support/monado/psvr2")
        let own = folder.appending(path: "calibration.json")
        if FileProbe.exists(own) { return .own(own) }
        let starting = [folder.appending(path: "sense_nominal_calibration.json")]
            + (installation.prefix.map { [installedURL(prefix: $0)] } ?? [])
        return starting.first(where: FileProbe.exists).map(ControllerCalibration.starting) ?? .none
    }
}

/// Capabilities discovered passively from the installed Monado binaries.
public struct CalibrationCapabilities: Sendable, Equatable {
    public var monadoCtlURL: URL?
    public var senseCalibrateURL: URL?
    public var supportsPlayArea: Bool
    public var supportsRoomScan: Bool
    public var supportsSenseCalCapture: Bool
    public var supportsJSON: Bool
    public var supportsControllerFloor: Bool

    public init(
        monadoCtlURL: URL? = nil,
        senseCalibrateURL: URL? = nil,
        supportsPlayArea: Bool = false,
        supportsRoomScan: Bool = false,
        supportsSenseCalCapture: Bool = false,
        supportsJSON: Bool = false,
        supportsControllerFloor: Bool = false
    ) {
        self.monadoCtlURL = monadoCtlURL
        self.senseCalibrateURL = senseCalibrateURL
        self.supportsPlayArea = supportsPlayArea
        self.supportsRoomScan = supportsRoomScan
        self.supportsSenseCalCapture = supportsSenseCalCapture
        self.supportsJSON = supportsJSON
        self.supportsControllerFloor = supportsControllerFloor
    }

    public var supportsSenseCalibration: Bool {
        supportsSenseCalCapture && senseCalibrateURL != nil
    }

    public static func inspect(installation: MonadoInstallation) -> CalibrationCapabilities {
        let ctl = installation.tools["monado-ctl"]
        let calibrate = installation.tools["monado-sense-calibrate"]
        guard let ctl else {
            return CalibrationCapabilities(monadoCtlURL: nil, senseCalibrateURL: calibrate)
        }
        let needles: Set<String> = ["play-area", "room-scan", "sense-cal", "candidate_ready", "Waiting for PS VR2 tracking and the WSI play-area editor."]
        let found = FileProbe.containsEmbeddedStrings(needles, in: ctl)
        return CalibrationCapabilities(
            monadoCtlURL: ctl,
            senseCalibrateURL: calibrate,
            supportsPlayArea: found.contains("play-area"),
            supportsRoomScan: found.contains("room-scan"),
            supportsSenseCalCapture: found.contains("sense-cal"),
            supportsJSON: found.contains("candidate_ready"),
            supportsControllerFloor: found.contains("Waiting for PS VR2 tracking and the WSI play-area editor.")
        )
    }
}

/// JSON output from `monado-ctl --json --play-area <action>`.
public struct PlayAreaStatusJSON: Codable, Sendable, Equatable {
    public var points: Int
    public var editing: Bool
    public var confirmed: Bool
    public var cancelled: Bool?
    public var hasBounds: Bool?
    public var boundsX: Double?
    public var boundsY: Double?

    enum CodingKeys: String, CodingKey {
        case points, editing, confirmed, cancelled
        case hasBounds = "has_bounds"
        case boundsX = "bounds_x"
        case boundsY = "bounds_y"
    }
}

/// Live streaming JSON line from `monado-ctl --json --room-scan setup|status`.
public struct RoomScanProgress: Codable, Sendable, Equatable {
    public var active: Bool
    public var keyframesFused: Int
    public var triangleCount: Int
    public var hasFloorY: Bool
    public var floorY: Double
    public var candidateReady: Bool

    enum CodingKeys: String, CodingKey {
        case active
        case keyframesFused = "keyframes_fused"
        case triangleCount = "triangle_count"
        case hasFloorY = "has_floor_y"
        case floorY = "floor_y"
        case candidateReady = "candidate_ready"
    }
}

/// Live streaming JSON line from `monado-ctl --json --sense-cal capture|status`.
public struct SenseCalCaptureProgress: Codable, Sendable, Equatable {
    public static let targetFrames = 12
    public static let targetObservationsPerCamera = 30

    public var active: Bool
    public var frames: Int
    public var observations: [Int]
    public var path: String

    public var isReadyToSolve: Bool {
        frames >= Self.targetFrames
            && observations.count == 4
            && observations.allSatisfy { $0 >= Self.targetObservationsPerCamera }
    }
}

/// JSON report from `monado-sense-calibrate`.
public struct SenseCalibrateReport: Codable, Sendable, Equatable {
    public var usableFrames: Int
    public var observationsPerCamera: [Int]?
    public var initialRMSPx: Double?
    public var finalRMSPx: Double?
    public var finalP95Px: Double?
    public var runtimeUsable: Bool
    public var error: String?

    enum CodingKeys: String, CodingKey {
        case usableFrames = "usable_frames"
        case observationsPerCamera = "observations_per_camera"
        case initialRMSPx = "initial_rms_px"
        case finalRMSPx = "final_rms_px"
        case finalP95Px = "final_p95_px"
        case runtimeUsable = "runtime_usable"
        case error
    }
}

/// Helpers for invoking `monado-ctl` and `monado-sense-calibrate`.
public enum PlayAreaCalibration {
    /// Environment overrides forwarded from Monado's LaunchAgent so `monado-ctl`
    /// connects to the exact same socket / XPC service.
    public static func ipcEnvironment(from installation: MonadoInstallation, base: [String: String] = ProcessInfo.processInfo.environment) -> [String: String] {
        var env = base
        let serviceEnv = installation.agent?.environment ?? [:]
        for key in ["XDG_RUNTIME_DIR", "XDG_CACHE_HOME", "XRT_MACOS_METAL_IPC_SERVICE_NAME", "XRT_MACOS_PLAY_AREA_FILE", "PSVR2_SENSE_CAL_DUMP"] {
            if let value = serviceEnv[key], !value.isEmpty {
                env[key] = value
            }
        }
        return env
    }

    /// Output path where TXR stores a newly self-calibrated Sense 6DoF JSON file.
    public static func calibratedOutputURL(headsetSerial: String?, context: DiscoveryContext) -> URL {
        let dir = context.support("Calibrations")
        let sanitized = headsetSerial?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
        let name = (sanitized?.isEmpty == false) ? "psvr2-sense-\(sanitized!).json" : "psvr2-sense-calibration.json"
        return dir.appending(path: name)
    }

    /// Looks for a nominal 4-camera Sense calibration JSON file that can seed `monado-sense-calibrate`.
    public static func defaultNominalCalibrationURL(installation: MonadoInstallation, context: DiscoveryContext) -> URL? {
        var candidates: [URL] = []
        if let configured = installation.agent?.environment["PSVR2_SENSE_6DOF_CALIBRATION"], !configured.isEmpty {
            candidates.append(URL(fileURLWithPath: configured))
        }
        if let prefix = installation.prefix {
            candidates.append(prefix.appending(path: "share/monado/psvr2/sense_nominal_calibration.json"))
            candidates.append(prefix.appending(path: "share/monado/psvr2/nominal_calibration.json"))
        }
        candidates.append(context.home("Library/Application Support/monado/psvr2/sense_nominal_calibration.json"))
        candidates.append(context.home("Library/Application Support/monado/psvr2/calibration.json"))
        return candidates.first(where: FileProbe.exists)
    }

    /// Decodes the last valid JSON object of type `T` from newline-delimited stdout.
    public static func decodeLastJSON<T: Decodable>(_ type: T.Type, from output: String) -> T? {
        let decoder = JSONDecoder()
        for line in output.components(separatedBy: .newlines).reversed() {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.hasPrefix("{"), let data = trimmed.data(using: .utf8) else { continue }
            if let decoded = try? decoder.decode(T.self, from: data) {
                return decoded
            }
        }
        return nil
    }

    /// Runs `monado-sense-calibrate` and returns the parsed JSON report.
    public static func runSenseCalibrate(
        tool: URL,
        nominalCalibration: URL,
        observations: URL,
        output: URL,
        headsetSerial: String? = nil,
        runner: any CommandRunning = ProcessCommandRunner()
    ) async throws -> SenseCalibrateReport {
        try FileManager.default.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)
        var arguments = [nominalCalibration.path, observations.path, "--output", output.path]
        if let headsetSerial, !headsetSerial.isEmpty {
            arguments += ["--headset-serial", headsetSerial]
        }
        let result = try await runner.run(tool.path, arguments: arguments, timeout: 60)
        if let report = decodeLastJSON(SenseCalibrateReport.self, from: result.standardOutput) {
            return report
        }
        let message = result.combinedOutput.isEmpty
            ? "monado-sense-calibrate exited with status \(result.exitCode)."
            : result.combinedOutput
        throw CommandRunnerError.launchFailed(executable: tool.lastPathComponent, reason: message)
    }
}

/// Runs an interactive CLI tool (`monado-ctl`) while streaming stdout lines and allowing clean SIGTERM cancellation.
public final class StreamingCommandSession: @unchecked Sendable {
    private let process = Process()
    private let lock = NSLock()
    private var cancelled = false

    public let lines: AsyncStream<String>
    private var stderrBuffer = Data()

    public init(executable: URL, arguments: [String], environment: [String: String]) throws {
        process.executableURL = executable
        process.arguments = arguments
        process.environment = environment
        process.standardInput = FileHandle.nullDevice

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        let (stream, continuation) = AsyncStream.makeStream(of: String.self)
        self.lines = stream

        let lineAccumulator = LineAccumulator { line in
            continuation.yield(line)
        }

        stdoutPipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
            } else {
                lineAccumulator.append(data)
            }
        }

        stderrPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
            } else {
                self?.appendStderr(data)
            }
        }

        process.terminationHandler = { [weak self] _ in
            stdoutPipe.fileHandleForReading.readabilityHandler = nil
            stderrPipe.fileHandleForReading.readabilityHandler = nil
            lineAccumulator.append(stdoutPipe.fileHandleForReading.readDataToEndOfFile())
            lineAccumulator.finish()
            let errTail = stderrPipe.fileHandleForReading.readDataToEndOfFile()
            if !errTail.isEmpty { self?.appendStderr(errTail) }
            continuation.finish()
        }

        do {
            try process.run()
        } catch {
            stdoutPipe.fileHandleForReading.readabilityHandler = nil
            stderrPipe.fileHandleForReading.readabilityHandler = nil
            continuation.finish()
            throw CommandRunnerError.launchFailed(executable: executable.path, reason: error.localizedDescription)
        }
    }

    private func appendStderr(_ data: Data) {
        lock.withLock { stderrBuffer.append(data) }
    }

    public var standardError: String {
        lock.withLock { String(decoding: stderrBuffer, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    public var wasCancelled: Bool {
        lock.withLock { cancelled }
    }

    public func cancel() {
        lock.withLock { cancelled = true }
        if process.isRunning {
            process.terminate()
        }
    }

    public func waitForExit() async -> Int32 {
        await withCheckedContinuation { continuation in
            if !process.isRunning {
                continuation.resume(returning: process.terminationStatus)
                return
            }
            DispatchQueue.global(qos: .utility).async { [process] in
                process.waitUntilExit()
                continuation.resume(returning: process.terminationStatus)
            }
        }
    }
}

private final class LineAccumulator: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer = Data()
    private let onLine: @Sendable (String) -> Void

    init(onLine: @escaping @Sendable (String) -> Void) {
        self.onLine = onLine
    }

    func append(_ data: Data) {
        let emitted: [String] = lock.withLock {
            buffer.append(data)
            var result: [String] = []
            while let newline = buffer.firstIndex(of: 0x0A) {
                let slice = buffer.subdata(in: buffer.startIndex..<newline)
                buffer.removeSubrange(buffer.startIndex...newline)
                result.append(String(decoding: slice, as: UTF8.self))
            }
            return result
        }
        for line in emitted { onLine(line) }
    }

    func finish() {
        let remainder: String? = lock.withLock {
            guard !buffer.isEmpty else { return nil }
            let text = String(decoding: buffer, as: UTF8.self)
            buffer.removeAll()
            return text
        }
        if let remainder, !remainder.isEmpty { onLine(remainder) }
    }
}
