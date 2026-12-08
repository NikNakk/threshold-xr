import Foundation

/// Background depth for the clips the user plays or asks for: a queue of A1 originals, each run through
/// `swiftxr-shell --generate-spherical-depth-insv` in its own low-priority process (DA360 on the Neural
/// Engine plus its scale track), one at a time. Sidecars live in Application Support under the
/// recording's SHA-256, so they follow a clip across renames and drives. The queue is saved and resumed
/// at launch, and a stopped job resumes where its sidecar ends.
///
/// Opening a clip puts it first and pauses any other job; playback attaches its sidecar as soon as the
/// first frames are written (`ShellVideoMode`), with direct video for frames not yet reached.
@MainActor
final class INSVDepthLibrary: ObservableObject {
    static let shared = INSVDepthLibrary()

    enum State: Equatable {
        case none
        case queued
        case hashing
        case generating(fraction: Double)
        case ready
        /// Part written, not queued (a run stopped and the queue was cleared).
        case partial
        case failed(String)

        var label: String? {
            switch self {
            case .none: return nil
            case .queued: return "Depth queued"
            case .hashing: return "Depth: reading clip"
            case let .generating(fraction): return String(format: "Depth %.0f%%", fraction * 100)
            case .ready: return "Depth ready"
            case .partial: return "Depth partial"
            case .failed: return "Depth failed"
            }
        }
    }

    @Published private(set) var states: [String: State] = [:]
    let root: URL
    /// DA360 Small for the Neural Engine (the depth project's DA360SmallF16-ane352.mlpackage):
    /// THRESHOLD_DA360_MODEL, or Models/ in Application Support. Nil: no background depth.
    let modelURL: URL?

    private var queue: [String] = []
    private var running: (path: String, process: Process)?
    private var preempted: Set<String> = []
    private var hashes: [String: String] = [:]
    private var retry: Task<Void, Never>?

    private init() {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SwiftXRShell", isDirectory: true)
        // THRESHOLD_DEPTH_LIBRARY: another folder for the queue and its sidecars (tests).
        root = ProcessInfo.processInfo.environment["THRESHOLD_DEPTH_LIBRARY"].map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? support.appendingPathComponent("Depth", isDirectory: true)
        let model = ProcessInfo.processInfo.environment["THRESHOLD_DA360_MODEL"].map { URL(fileURLWithPath: $0) }
            ?? support.appendingPathComponent("Models/DA360SmallF16-ane352.mlpackage")
        modelURL = FileManager.default.fileExists(atPath: model.path) ? model : nil
        if modelURL == nil { print("[depth] No DA360 model at \(model.path): background depth is off") }
        queue = (try? JSONDecoder().decode([String].self, from: Data(contentsOf: queueURL))) ?? []
        queue = queue.filter { FileManager.default.fileExists(atPath: $0) }
        for path in queue { states[path] = .queued }
        pump()
    }

    private var queueURL: URL { root.appendingPathComponent("queue.json") }

    var isAvailable: Bool { modelURL != nil }
    var isIdle: Bool { running == nil && queue.isEmpty }

    static func isDepthCandidate(_ path: String) -> Bool { URL(fileURLWithPath: path).pathExtension.lowercased() == "insv" }

    func sidecarURL(forHash hash: String) -> URL { root.appendingPathComponent("\(hash).insvdepth", isDirectory: true) }

    /// The sidecar for a clip, once its hash is known (instant when cached; reads the file otherwise).
    func sidecarURL(forClip path: String) async throws -> URL {
        sidecarURL(forHash: try await hash(path))
    }

    func state(for path: String) -> State { states[path] ?? .none }

    /// Fills in states for listed clips from what is already on disk, without reading any clip.
    func refresh(_ paths: [String]) {
        for path in paths where Self.isDepthCandidate(path) && states[path] == nil {
            guard let hash = hashes[path] ?? INSVDepthSidecar.knownContentHash(sourceURL: URL(fileURLWithPath: path)) else { continue }
            hashes[path] = hash
            states[path] = Self.sidecarState(sidecarURL(forHash: hash))
        }
    }

    /// Adds a clip; `first` (opening it for playback) moves it to the front and pauses another job.
    func enqueue(_ path: String, first: Bool = false) {
        guard isAvailable, Self.isDepthCandidate(path), state(for: path) != .ready else { return }
        if running?.path == path { return }
        queue.removeAll { $0 == path }
        if first { queue.insert(path, at: 0) } else { queue.append(path) }
        states[path] = .queued
        save()
        if first, let running, running.path != path {
            print("[depth] Pausing \(running.path) for \(path)")
            preempted.insert(running.path)
            running.process.terminate()  // its sidecar resumes later where it stopped
        }
        pump()
    }

    private func pump() {
        guard running == nil, let modelURL, let path = queue.first else { return }
        Task { await start(path, model: modelURL) }
    }

    private func start(_ path: String, model: URL) async {
        guard running == nil else { return }
        let hash: String
        do {
            if hashes[path] == nil { states[path] = .hashing }
            hash = try await self.hash(path)
        } catch {
            finish(path, .failed(error.localizedDescription))
            return
        }
        guard running == nil, queue.first == path else { pump(); return }
        let destination = sidecarURL(forHash: hash)
        if Self.sidecarState(destination) == .ready { finish(path, .ready); return }

        let process = Process()
        process.executableURL = Bundle.main.executableURL
        process.arguments = ["--generate-spherical-depth-insv", path, model.path, destination.path, "0", "all", "1"]
        process.qualityOfService = .utility
        let output = Pipe(), errors = Pipe()
        process.standardOutput = output
        process.standardError = errors
        let lastError = LastLine()
        output.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let text = String(decoding: handle.availableData, as: UTF8.self)
            for line in text.split(separator: "\n") where line.hasPrefix("Progress ") {
                let parts = line.split(separator: " ").compactMap { Double($0) }
                guard parts.count == 2, parts[1] > 0 else { continue }
                Task { @MainActor in self?.states[path] = .generating(fraction: min(parts[0] / parts[1], 1)) }
            }
            for line in text.split(separator: "\n") where line.contains("Error") || line.contains("INSV:") {
                lastError.set(String(line))
            }
        }
        errors.fileHandleForReading.readabilityHandler = { handle in
            let text = String(decoding: handle.availableData, as: UTF8.self)
            if let line = text.split(separator: "\n").last { lastError.set(String(line)) }
        }
        process.terminationHandler = { [weak self] process in
            output.fileHandleForReading.readabilityHandler = nil
            errors.fileHandleForReading.readabilityHandler = nil
            let status = process.terminationStatus
            let message = lastError.value
            Task { @MainActor in self?.ended(path, destination: destination, status: status, message: message) }
        }
        do {
            try process.run()
            running = (path, process)
            states[path] = .generating(fraction: 0)
            print("[depth] Generating \(path) → \(destination.lastPathComponent)")
        } catch {
            finish(path, .failed(error.localizedDescription))
        }
    }

    private func ended(_ path: String, destination: URL, status: Int32, message: String) {
        running = nil
        if preempted.remove(path) != nil {
            states[path] = .queued  // stays in the queue, behind the clip that displaced it
            pump()
            return
        }
        if status == 0, Self.sidecarState(destination) == .ready {
            print("[depth] Finished \(path)")
            finish(path, .ready)
        } else if message.contains(INSVDepthSidecar.inUseMessage) {
            // Another generator owns this sidecar; look again later.
            states[path] = .queued
            queue.removeAll { $0 == path }
            queue.append(path)
            retry?.cancel()
            retry = Task { [weak self] in
                try? await Task.sleep(for: .seconds(30))
                self?.pump()
            }
            if queue.count > 1 { pump() }
        } else {
            print("[depth] Failed \(path) (status \(status)): \(message)")
            finish(path, .failed(message.isEmpty ? "status \(status)" : message))
        }
    }

    private func finish(_ path: String, _ state: State) {
        queue.removeAll { $0 == path }
        states[path] = state
        save()
        pump()
    }

    private func hash(_ path: String) async throws -> String {
        if let known = hashes[path] { return known }
        let url = URL(fileURLWithPath: path)
        let value = try await Task.detached(priority: .utility) { try INSVDepthSidecar.cachedContentHash(sourceURL: url) }.value
        hashes[path] = value
        return value
    }

    private func save() {
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try? JSONEncoder().encode(queue).write(to: queueURL, options: .atomic)
    }

    private nonisolated static func sidecarState(_ directory: URL) -> State {
        guard let data = try? Data(contentsOf: directory.appendingPathComponent("manifest.json")),
              let manifest = try? JSONDecoder().decode(INSVDepthSidecar.Manifest.self, from: data) else { return .none }
        return manifest.isComplete ? .ready : .partial
    }
}

/// The last error line a generator printed, written from pipe callbacks.
private final class LastLine: @unchecked Sendable {
    private let lock = NSLock()
    private var line = ""
    func set(_ value: String) { lock.withLock { line = value } }
    var value: String { lock.withLock { line } }
}
