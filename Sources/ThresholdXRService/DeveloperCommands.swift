import CryptoKit
import Darwin
import Foundation
import ThresholdCore

enum DeveloperCommands {
    private static let usage = """
        Usage:
          threshold-xr-service dev smoke --output DIRECTORY [--runtime MANIFEST] [--sdk-prefix DIRECTORY]
          threshold-xr-service dev compare BASELINE CANDIDATE
          threshold-xr-service dev probe {metal,vulkan,d3d11,openbrush,talos,hl2vr,earth,alyx-input} --output DIRECTORY [--replay FILE]
          threshold-xr-service dev probe compare-game BASELINE CANDIDATE
          threshold-xr-service dev stack {save,list,diff,activate} --help
          threshold-xr-service dev test {list,run,compare} --help

        Smoke uses the installed Monado LaunchAgent and temporarily selects its simulator.
        The output directory must be new. Compare accepts report directories or report.json files.
        """

    static func run(_ arguments: [String]) async throws -> Int32 {
        switch arguments.first {
        case "--help":
            print(usage)
            return 0
        case "stack", "test", "probe":
            let isProbe = arguments.first == "probe"
            guard let script = probeSource()?.deletingLastPathComponent().appending(path: isProbe ? "Regression/probe.py" : "Regression/suite.py"),
                  let helper = Bundle.main.executableURL else { throw CommandError("Regression resources missing.") }
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            process.arguments = ["-I", "-B", script.path] + (isProbe ? Array(arguments.dropFirst()) : [helper.path] + arguments)
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus
        case "smoke":
            let options = try SmokeOptions(Array(arguments.dropFirst()), usage: usage)
            let run = Task { try await smoke(options) }
            let signals = [SIGINT, SIGTERM].map { number in
                signal(number, SIG_IGN)
                let source = DispatchSource.makeSignalSource(signal: number)
                source.setEventHandler { run.cancel() }
                source.resume()
                return source
            }
            defer { signals.forEach { $0.cancel() } }
            return try await run.value
        case "compare" where arguments.count == 3:
            return compare(try readReport(arguments[1]), try readReport(arguments[2]))
        default:
            throw CommandError(usage)
        }
    }

    private struct CommandError: LocalizedError {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }

    private struct SmokeOptions: Sendable {
        let output: URL
        let manifest: URL?
        let sdk: URL

        init(_ arguments: [String], usage: String) throws {
            guard arguments.count.isMultiple(of: 2) else { throw CommandError(usage) }
            var options: [String: URL] = [:]
            for index in stride(from: 0, to: arguments.count, by: 2) {
                let name = arguments[index]
                guard ["--output", "--runtime", "--sdk-prefix"].contains(name), options[name] == nil,
                      !arguments[index + 1].isEmpty else { throw CommandError(usage) }
                options[name] = URL(fileURLWithPath: arguments[index + 1]).standardizedFileURL
            }
            guard let output = options["--output"] else { throw CommandError(usage) }
            self.output = output
            manifest = options["--runtime"]
            sdk = options["--sdk-prefix"] ?? URL(fileURLWithPath: "/usr/local")
        }
    }

    private struct Report: Codable {
        let schemaVersion: Int
        let startedAt: Date
        let operatingSystem: String
        let hardwareModel: String
        var stage = "setup"
        var failure: String?
        var simulatorRestoration: String?
        var logCaptureWarning: String?
        var priorPreset: String?
        var manifest: String?
        var runtimeLibrarySHA256: String?
        var loaderSHA256: String?
        var probeSHA256: String?
        var monadoBuild: String?
        var serviceSHA256: String?
        var runtimeName: String?
        var probeError: String?
        var submittedFrames = 0
        var medianSubmitMilliseconds: Double?
        var p95SubmitMilliseconds: Double?

        var passed: Bool { stage == "complete" && failure == nil && simulatorRestoration == nil }
        var outcome: String {
            if passed { return "Passed" }
            if failure == nil && simulatorRestoration != nil { return "Failed at simulator restoration" }
            return "Failed at \(stage)"
        }

        var summary: String {
            var lines = [
                outcome,
                "Runtime manifest: \(manifest ?? "unresolved")",
                "Monado build: \(monadoBuild ?? "unknown")",
                "Runtime: \(runtimeName ?? "unavailable")",
                "Submitted stereo frames: \(submittedFrames)",
            ]
            if let medianSubmitMilliseconds, let p95SubmitMilliseconds {
                lines.append(String(format: "App frame submission (median / p95): %.3f / %.3f ms",
                                    medianSubmitMilliseconds, p95SubmitMilliseconds))
            }
            if let failure { lines.append(failure) }
            if let probeError { lines.append(probeError) }
            if let simulatorRestoration { lines.append("Simulator restoration failed: \(simulatorRestoration)") }
            if let logCaptureWarning { lines.append(logCaptureWarning) }
            return lines.joined(separator: "\n")
        }

        mutating func readProbeLog(_ url: URL) {
            guard let data = try? Data(contentsOf: url) else { return }
            let lines = String(decoding: data, as: UTF8.self).split(separator: "\n")
            var samples: [Double] = []
            for line in lines {
                if line.hasPrefix("stage=") { stage = String(line.dropFirst("stage=".count)) }
                if line.hasPrefix("runtime=") { runtimeName = String(line.dropFirst("runtime=".count)) }
                if line.hasPrefix("error=") { probeError = String(line.dropFirst("error=".count)) }
                if line.hasPrefix("submit_ns="), let duration = Double(line.dropFirst("submit_ns=".count)),
                   duration.isFinite, duration >= 0 {
                    samples.append(duration / 1_000_000)
                }
            }
            samples.sort()
            submittedFrames = samples.count
            if !samples.isEmpty {
                let midpoint = (samples.count - 1) / 2
                medianSubmitMilliseconds = (samples[midpoint] + samples[samples.count / 2]) / 2
                p95SubmitMilliseconds = samples[Int(ceil(Double(samples.count) * 0.95)) - 1]
            }
        }
    }

    private static func smoke(_ options: SmokeOptions) async throws -> Int32 {
        let fm = FileManager.default
        guard mkdir(options.output.path, S_IRWXU) == 0 else {
            let error = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            throw CommandError("Could not create new output directory \(options.output.path): \(error.localizedDescription)")
        }
        let context = DiscoveryContext.current()
        let presets = MonadoServicePresets(context: context)
        let service = LaunchdService(label: MonadoInstallation.serviceLabel, domain: context.launchdDomain,
                                     runner: ProcessCommandRunner())
        var report = Report(schemaVersion: 1, startedAt: Date(),
                            operatingSystem: ProcessInfo.processInfo.operatingSystemVersionString,
                            hardwareModel: hardwareModel())
        var restore = false
        var lock: Int32 = -1
        var serviceLogs: [(url: URL, offset: UInt64)] = []
        defer {
            if lock >= 0 { close(lock) }
            try? fm.removeItem(at: options.output.appending(path: "openxr-smoke"))
        }

        do {
            let installation = MonadoInstallation.discover(context: context)
            guard let manifest = options.manifest ?? installation.runtimeManifest?.url else {
                throw CommandError("The installed Monado runtime manifest could not be resolved.")
            }
            report.manifest = manifest.path
            report.monadoBuild = installation.buildTag
            report.runtimeLibrarySHA256 = OpenXRRuntimeManifest.load(manifest)?.libraryURL.flatMap(fileHash)
            report.serviceSHA256 = installation.serviceExecutable.flatMap(fileHash)
            let probe = try await buildProbe(options, report: &report)
            try Task.checkCancellation()

            // Serialize smoke runs for this login. Other service users can still use the normal
            // preset controls, so only start when Monado is waiting for on-demand activation.
            report.stage = "simulator"
            lock = try openSmokeLock(context)
            let status = try await service.status()
            guard status.state == .loadedIdle, status.plistPath == installation.agentPlistURL.path else {
                throw CommandError("The installed Monado LaunchAgent must be loaded and idle before a smoke run.")
            }
            let previous = try presets.current()
            report.priorPreset = previous.title
            if previous == .simulator {
                let settings = installation.agent?.environment ?? [:]
                guard settings["XRT_COMPOSITOR_FORCE_DEBUG_IMAGE"] == "1",
                      settings["SIMULATED_ROTATE"] == "0",
                      settings["SIMULATED_ROTATE_PITCH_DEG"] == "0.0",
                      settings["SIMULATED_ROTATE_YAW_DEG"] == "0.0",
                      settings["SIMULATED_DISPLAY_WIDTH"] == "4000",
                      settings["SIMULATED_DISPLAY_HEIGHT"] == "2040" else {
                    throw CommandError("Exit the active simulator before running the fixed offscreen smoke workload.")
                }
            } else {
                var simulation = MonadoServicePresets.Simulation()
                simulation.offscreen = true
                _ = try await presets.apply(.simulator, simulation: simulation)
                restore = true
            }

            serviceLogs = Array(Set(installation.serviceLogURLs)).sorted { $0.path < $1.path }.map { url in
                let size = (try? fm.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.uint64Value
                return (url, size ?? 0)
            }
            report.stage = "runtime"
            var environment = context.environment
            environment["XR_RUNTIME_JSON"] = manifest.path
            environment["XRT_MACOS_CLIENT_COMPOSITOR"] = installation.clientSessionVariables["XRT_MACOS_CLIENT_COMPOSITOR"] ?? "1"
            let log = options.output.appending(path: "probe.log")
            defer { report.readProbeLog(log) }
            try await runProcess(probe, [], environment: environment, log: log, timeout: .seconds(30))
        } catch {
            report.failure = error is CancellationError ? "Smoke run interrupted." : error.localizedDescription
        }

        if restore {
            // A cancelled smoke task still needs a live task to run launchctl and restore the preset.
            let priorPreset = report.priorPreset
            do {
                try await Task.detached {
                    _ = try await presets.exitSimulator()
                    guard try presets.current().title == priorPreset else {
                        throw CommandError("Monado did not return to the previous preset.")
                    }
                }.value
            } catch {
                report.simulatorRestoration = error.localizedDescription
            }
        }
        for (index, entry) in serviceLogs.enumerated() {
            guard fm.fileExists(atPath: entry.url.path) else { continue }
            do {
                let handle = try FileHandle(forReadingFrom: entry.url)
                defer { try? handle.close() }
                let end = try handle.seekToEnd()
                let start = entry.offset <= end ? entry.offset : 0
                // Bound the excerpt, even if Monado was running with verbose tracing.
                try handle.seek(toOffset: max(start, end - min(end, 512 * 1024)))
                if let log = try handle.read(upToCount: 512 * 1024), !log.isEmpty {
                    try log.write(to: options.output.appending(path: "monado-\(index + 1).log"))
                }
            } catch {
                report.logCaptureWarning = "Could not collect every Monado log excerpt: \(error.localizedDescription)"
            }
        }
        if report.failure == nil && (report.stage != "complete" || report.submittedFrames != 120) {
            report.failure = "The probe exited without completing all 120 stereo submissions and OpenXR shutdown."
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(report).write(to: options.output.appending(path: "report.json"), options: .atomic)
        try (report.summary + "\n").write(to: options.output.appending(path: "summary.txt"), atomically: true, encoding: .utf8)
        print(report.summary)
        print("Report: \(options.output.path)")
        return report.passed ? 0 : 1
    }

    private static func buildProbe(_ options: SmokeOptions, report: inout Report) async throws -> URL {
        report.stage = "build"
        let include = options.sdk.appending(path: "include")
        let library = options.sdk.appending(path: "lib/libopenxr_loader.dylib")
        guard FileManager.default.isReadableFile(atPath: include.appending(path: "openxr/openxr_platform.h").path),
              let loaderHash = fileHash(library) else {
            throw CommandError("An OpenXR SDK with Metal headers and the loader is required at \(options.sdk.path). Use --sdk-prefix for a different installation.")
        }
        guard let source = probeSource() else {
            throw CommandError("OpenXRSmoke.m is missing from the service helper's resources.")
        }
        report.loaderSHA256 = loaderHash
        report.probeSHA256 = fileHash(source)
        let probe = options.output.appending(path: "openxr-smoke")
        try await runProcess(URL(fileURLWithPath: "/usr/bin/xcrun"), [
            "clang", "-O2", "-Wall", "-Wextra", "-fobjc-arc", "-I", include.path, source.path,
            "-framework", "Foundation", "-framework", "Metal", library.path,
            "-Xlinker", "-rpath", "-Xlinker", library.deletingLastPathComponent().path, "-o", probe.path,
        ], log: options.output.appending(path: "build.log"), timeout: .seconds(60))
        return probe
    }

    /// Finds the probe source beside the running executable, not through argv[0] (a bare name
    /// when run from PATH) or Bundle.module (which traps when its build folder is gone).
    private static func probeSource() -> URL? {
        guard let executable = Bundle.main.executableURL?.resolvingSymlinksInPath() else { return nil }
        let name = "ThresholdXR_ThresholdXRService.bundle"
        let folder = executable.deletingLastPathComponent()
        let candidates = [
            folder.deletingLastPathComponent().appending(path: "Resources/\(name)"),  // Contents/Helpers → Contents/Resources
            folder.appending(path: name),                                            // SwiftPM build folder
        ]
        return candidates.lazy.compactMap { Bundle(url: $0)?.url(forResource: "OpenXRSmoke", withExtension: "m") }.first
    }

    private static func runProcess(_ executable: URL, _ arguments: [String],
                                   environment: [String: String]? = nil, log: URL,
                                   timeout: Duration) async throws {
        try Task.checkCancellation()
        try Data().write(to: log)
        let handle = try FileHandle(forWritingTo: log)
        defer { try? handle.close() }
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.environment = environment
        process.standardOutput = handle
        process.standardError = handle
        try process.run()
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while process.isRunning && clock.now < deadline && !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(50))
        }
        if process.isRunning {
            kill(process.processIdentifier, SIGKILL)
            process.waitUntilExit()
            try Task.checkCancellation()
            throw CommandError("\(executable.lastPathComponent) timed out. See \(log.lastPathComponent).")
        }
        try Task.checkCancellation()
        guard process.terminationStatus == 0 else {
            let event = process.terminationReason == .uncaughtSignal ? "signal" : "status"
            throw CommandError("\(executable.lastPathComponent) exited with \(event) \(process.terminationStatus). See \(log.lastPathComponent).")
        }
    }

    private static func openSmokeLock(_ context: DiscoveryContext) throws -> Int32 {
        let path = context.home("Library/Application Support/Threshold XR")
        try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
        let descriptor = open(path.appending(path: "dev-smoke.lock").path,
                              O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            close(descriptor)
            throw CommandError("Could not lock the simulator for this smoke run. Check whether another smoke run is active.")
        }
        return descriptor
    }

    private static func fileHash(_ url: URL) -> String? {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func hardwareModel() -> String {
        var size = 0
        guard sysctlbyname("hw.model", nil, &size, nil, 0) == 0, size > 0 else { return "unknown" }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctlbyname("hw.model", &buffer, &size, nil, 0) == 0 else { return "unknown" }
        return String(decoding: buffer.prefix { $0 != 0 }, as: UTF8.self)
    }

    private static func readReport(_ path: String) throws -> Report {
        var url = URL(fileURLWithPath: path)
        var directory: ObjCBool = false
        if FileManager.default.fileExists(atPath: url.path, isDirectory: &directory), directory.boolValue {
            url.append(path: "report.json")
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let data = try Data(contentsOf: url)
        struct Version: Decodable { let schemaVersion: Int }
        guard try decoder.decode(Version.self, from: data).schemaVersion == 1 else {
            throw CommandError("Unsupported smoke report version in \(url.path).")
        }
        return try decoder.decode(Report.self, from: data)
    }

    private static func compare(_ baseline: Report, _ candidate: Report) -> Int32 {
        print("Baseline: \(baseline.outcome), \(baseline.submittedFrames) stereo frames")
        print("Candidate: \(candidate.outcome), \(candidate.submittedFrames) stereo frames")
        if let failure = candidate.failure { print(failure) }
        if let failure = candidate.probeError { print(failure) }
        if let failure = candidate.simulatorRestoration { print("Simulator restoration: \(failure)") }
        let fields = [
            ("Hardware model", baseline.hardwareModel, candidate.hardwareModel),
            ("macOS", baseline.operatingSystem, candidate.operatingSystem),
            ("Probe SHA-256", baseline.probeSHA256, candidate.probeSHA256),
            ("Loader SHA-256", baseline.loaderSHA256, candidate.loaderSHA256),
            ("Runtime manifest", baseline.manifest, candidate.manifest),
            ("Runtime library SHA-256", baseline.runtimeLibrarySHA256, candidate.runtimeLibrarySHA256),
            ("Monado build", baseline.monadoBuild, candidate.monadoBuild),
            ("Monado service SHA-256", baseline.serviceSHA256, candidate.serviceSHA256),
        ]
        for (label, before, after) in fields where before != after {
            print("\(label): \(before ?? "unknown") → \(after ?? "unknown")")
        }
        if baseline.passed, candidate.passed, baseline.hardwareModel == candidate.hardwareModel,
           baseline.operatingSystem == candidate.operatingSystem, baseline.probeSHA256 == candidate.probeSHA256,
           let beforeMedian = baseline.medianSubmitMilliseconds, let afterMedian = candidate.medianSubmitMilliseconds,
           let beforeP95 = baseline.p95SubmitMilliseconds, let afterP95 = candidate.p95SubmitMilliseconds {
            print(String(format: "App frame submission delta (median / p95): %+.3f / %+.3f ms",
                         afterMedian - beforeMedian, afterP95 - beforeP95))
        } else {
            print("Timing deltas require two passing runs on the same reported hardware model and OS with the same probe.")
        }
        return baseline.passed && candidate.passed ? 0 : 1
    }
}
