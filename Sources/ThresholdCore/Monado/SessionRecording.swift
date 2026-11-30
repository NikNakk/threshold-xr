import Foundation

@MainActor
public final class SessionRecording {
    public struct Options: Sendable {
        public var simulator = false
        public var rotate = false
        public var pitch = 0.0
        public var noMaps = false
        public var forceLOD0 = false
        public var lodBias = 0.0
        public var excludeFormats = ""
        public var watchResources = ""
        public init() {}
    }

    public let folder: URL
    public var report: URL { folder.appending(path: "marks.md") }

    private let context: DiscoveryContext
    private let appID: UInt32
    private let id: UUID
    private let process: Process
    private let input: FileHandle
    private let settings: NotProtonGameSettings
    private let restoresHeadset: Bool

    public static func start(context: DiscoveryContext, appID: UInt32, steamFolder: URL?,
                             options: Options) async throws -> SessionRecording {
        let settings = NotProtonGameSettings(context: context)
        guard settings.capabilities.recording else {
            throw ReleaseError.invalid("The installed NotProton runner needs session recording support.")
        }
        guard let script = Bundle.module.url(forResource: "session_marks", withExtension: "py", subdirectory: "PackageManager") else {
            throw ReleaseError.invalid("The session recorder is missing from this app build.")
        }
        let id = UUID()
        let folder = context.home("Library/Application Support/Threshold XR/Recordings/\(id.uuidString)")
        let ready = folder.appending(path: "recorder-ready")
        var arguments = ["-B", "-u", script.path, "--dir", folder.path, "--appid", String(appID),
                         "--ready-file", ready.path]
        if let steamFolder {
            let steamapps = steamFolder.deletingLastPathComponent().deletingLastPathComponent()
            arguments += ["--log", steamapps.appending(path: "compatdata/\(appID)/wineopenxr.log").path]
        }
        if options.noMaps { arguments.append("--no-foveation") }
        if options.forceLOD0 { arguments.append("--lod0") }
        guard options.lodBias.isFinite else { throw ReleaseError.invalid("Enter a finite LOD bias.") }
        if options.lodBias != 0 { arguments += ["--lod-bias", String(options.lodBias)] }
        let formats = options.excludeFormats.split { $0.isWhitespace || $0 == "," }
        for format in formats {
            guard let value = UInt32(format) else { throw ReleaseError.invalid("Enter numeric Vulkan format IDs.") }
            arguments += ["--exclude-format", String(value)]
        }
        for resource in options.watchResources.split(whereSeparator: { $0.isWhitespace || $0 == "," }) {
            let value = resource.hasPrefix("0x") ? resource.dropFirst(2) : resource[...]
            guard UInt64(value, radix: 16) != nil else { throw ReleaseError.invalid("Enter hexadecimal image IDs.") }
            arguments += ["--watch-resource", String(resource)]
        }
        let presets = MonadoServicePresets(context: context)
        let restoresHeadset = options.simulator ? try presets.current() != .simulator : false
        if restoresHeadset {
            var simulation = MonadoServicePresets.Simulation()
            simulation.rotate = options.rotate
            simulation.pitch = options.pitch
            _ = try await presets.apply(.simulator, simulation: simulation)
        }
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = arguments
        process.standardInput = pipe
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            // The shell resolves the recording folder from the UUID. The recorder creates
            // its own files, so the directory must exist and be empty when the process starts.
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try process.run()
            for _ in 0..<40 {
                if FileProbe.exists(ready) || !process.isRunning { break }
                try await Task.sleep(for: .milliseconds(50))
            }
            guard process.isRunning, FileProbe.exists(ready) else {
                throw ReleaseError.invalid("The session recorder did not become ready.")
            }
            try settings.setRecording(appID: appID, id: id, pid: process.processIdentifier)
        } catch {
            if process.isRunning { process.terminate() }
            if restoresHeadset {
                do { _ = try await presets.exitSimulator() }
                catch let restoration {
                    throw ReleaseError.invalid("Recording failed. \(error.localizedDescription) Restoring the headset also failed. \(restoration.localizedDescription)")
                }
            }
            throw error
        }
        return SessionRecording(context: context, appID: appID, id: id, folder: folder, process: process,
                                input: pipe.fileHandleForWriting, settings: settings, restoresHeadset: restoresHeadset)
    }

    private init(context: DiscoveryContext, appID: UInt32, id: UUID, folder: URL, process: Process,
                 input: FileHandle, settings: NotProtonGameSettings, restoresHeadset: Bool) {
        self.context = context
        self.appID = appID
        self.id = id
        self.folder = folder
        self.process = process
        self.input = input
        self.settings = settings
        self.restoresHeadset = restoresHeadset
    }

    public var usesTemporarySimulator: Bool { restoresHeadset }

    public func mark() throws {
        guard process.isRunning else { throw ReleaseError.invalid("The recorder has stopped.") }
        try input.write(contentsOf: Data("\n".utf8))
    }

    public func finish() async throws {
        if process.isRunning {
            try? input.write(contentsOf: Data("q\n".utf8))
        }
        try? input.close()
        for _ in 0..<100 {
            if !process.isRunning { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        if process.isRunning { process.terminate() }
        var errors: [String] = []
        do { try settings.clearRecording(appID: appID, id: id) }
        catch { errors.append(error.localizedDescription) }
        if restoresHeadset {
            do { _ = try await MonadoServicePresets(context: context).exitSimulator() }
            catch { errors.append(error.localizedDescription) }
        }
        if !FileProbe.exists(report) { errors.append("The recorder did not generate a marks report in \(folder.path).") }
        guard errors.isEmpty else { throw ReleaseError.invalid(errors.joined(separator: "\n")) }
    }
}
