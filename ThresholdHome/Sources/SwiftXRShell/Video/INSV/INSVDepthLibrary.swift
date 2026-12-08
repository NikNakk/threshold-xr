import Combine
import Foundation

/// Depth tracks for A1 originals, made only when the user asks: from the playback controls, or the
/// library row's depth button. Each runs `swiftxr-shell --generate-spherical-depth-insv` in its own
/// low-priority process (DA360 on the Neural Engine plus its scale track), one at a time. Sidecars live
/// in Application Support under the recording's SHA-256, so they follow a clip across renames and drives;
/// `clips.json` beside them remembers which clip each came from, for the depth track list.
///
/// Nothing starts at launch: a run stopped by quitting stays paused, and a later run resumes where its
/// sidecar ends. Playback attaches a clip's sidecar as soon as one exists (`ShellVideoMode`), with direct
/// video for frames not yet generated.
@MainActor
final class INSVDepthLibrary: ObservableObject {
    static let shared = INSVDepthLibrary()

    /// 1024 × 512 DA360 compresses to 190 KB a frame on the coast clip and 375 KB on a Devil Bath one
    /// (8 Dec 2026); estimates use 300 KB, about 540 MB per minute of 30 fps video.
    nonisolated static let bytesPerFrame: Double = 300_000
    /// The generator's rate alone on the Neural Engine with its scale track (depth project, section 42).
    nonisolated static let framesPerSecond: Double = 8

    enum State: Equatable {
        case none
        case queued
        case hashing
        case generating(fraction: Double, secondsLeft: Double?)
        /// Part written, not running: paused, stopped by quitting, or interrupted.
        case paused(fraction: Double?)
        case ready
        case failed(String)

        var label: String? {
            switch self {
            case .none: return nil
            case .queued: return "Depth queued"
            case .hashing: return "Depth: reading clip"
            case let .generating(fraction, _): return String(format: "Depth %.0f%%", fraction * 100)
            case let .paused(fraction): return fraction.map { String(format: "Depth paused %.0f%%", $0 * 100) } ?? "Depth paused"
            case .ready: return "Depth ready"
            case .failed: return "Depth failed"
            }
        }

        /// Queued or running.
        var isActive: Bool {
            switch self {
            case .queued, .hashing, .generating: return true
            default: return false
            }
        }
    }

    /// One sidecar on disk, for the depth track list.
    struct Track: Identifiable, Equatable {
        let hash: String
        let url: URL
        /// The clip it was made from, if known; nil for sidecars made before clips were recorded.
        let clipPath: String?
        let bytes: Int64
        let complete: Bool
        let fraction: Double?
        var id: String { hash }
        var name: String { clipPath.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "Unknown clip \(hash.prefix(8))" }
        var clipAvailable: Bool { clipPath.map { FileManager.default.fileExists(atPath: $0) } ?? false }
    }

    private struct ClipInfo: Codable {
        var path: String
        var duration: Double?
    }

    private enum StopReason { case preempt, pause, delete }

    @Published private(set) var states: [String: State] = [:]
    @Published private(set) var tracks: [Track] = []
    /// A sidecar about to be deleted: playback using it must let go first.
    let willDelete = PassthroughSubject<URL, Never>()
    let root: URL
    /// DA360 Small for the Neural Engine (the depth project's DA360SmallF16-ane352.mlpackage):
    /// THRESHOLD_DA360_MODEL, or Models/ in Application Support. Nil: depth generation is unavailable.
    let modelURL: URL?

    private var queue: [String] = []
    private var running: (path: String, process: Process)?
    private var stopReasons: [String: StopReason] = [:]
    private var stopWaiters: [String: [CheckedContinuation<Void, Never>]] = [:]
    private var rateStart: [String: (wall: Date, time: Double)] = [:]
    private var hashes: [String: String] = [:]
    private var clips: [String: ClipInfo] = [:]
    private var retry: Task<Void, Never>?

    private init() {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SwiftXRShell", isDirectory: true)
        // THRESHOLD_DEPTH_LIBRARY: another folder for the sidecars (tests).
        root = ProcessInfo.processInfo.environment["THRESHOLD_DEPTH_LIBRARY"].map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? support.appendingPathComponent("Depth", isDirectory: true)
        let model = ProcessInfo.processInfo.environment["THRESHOLD_DA360_MODEL"].map { URL(fileURLWithPath: $0) }
            ?? support.appendingPathComponent("Models/DA360SmallF16-ane352.mlpackage")
        modelURL = FileManager.default.fileExists(atPath: model.path) ? model : nil
        if modelURL == nil { print("[depth] No DA360 model at \(model.path): depth generation is off") }
        clips = (try? JSONDecoder().decode([String: ClipInfo].self, from: Data(contentsOf: clipsURL))) ?? [:]
        for (hash, info) in clips { hashes[info.path] = hash }
        // Earlier builds saved a queue and resumed it at launch; generation now starts only when asked.
        try? FileManager.default.removeItem(at: root.appendingPathComponent("queue.json"))
        reloadTracks()
    }

    private var clipsURL: URL { root.appendingPathComponent("clips.json") }

    var isAvailable: Bool { modelURL != nil }
    var isIdle: Bool { running == nil && queue.isEmpty }
    var totalBytes: Int64 { tracks.reduce(0) { $0 + $1.bytes } }

    static func isDepthCandidate(_ path: String) -> Bool { URL(fileURLWithPath: path).pathExtension.lowercased() == "insv" }

    /// Size and time for a clip's depth, before it is made.
    nonisolated static func estimate(duration: Double, frameInterval: Double) -> (bytes: Double, seconds: Double) {
        let frames = frameInterval > 0 ? duration / frameInterval : 0
        return (frames * bytesPerFrame, frames / framesPerSecond)
    }

    func sidecarURL(forHash hash: String) -> URL { root.appendingPathComponent("\(hash).insvdepth", isDirectory: true) }

    /// The sidecar for a clip, once its hash is known (instant when cached; reads the file otherwise).
    func sidecarURL(forClip path: String) async throws -> URL {
        sidecarURL(forHash: try await hash(path))
    }

    func state(for path: String) -> State { states[path] ?? .none }

    /// The clip whose depth is being made now.
    var runningClip: String? { running?.path }

    /// The size on disk of a clip's sidecar, if its hash is known and it exists.
    func trackBytes(forClip path: String) -> Int64? {
        guard let hash = hashes[path] else { return nil }
        return tracks.first { $0.hash == hash }?.bytes ?? Self.directoryBytes(sidecarURL(forHash: hash))
    }

    /// Fills in states for listed clips from what is already on disk, without reading any clip.
    func refresh(_ paths: [String]) {
        for path in paths where Self.isDepthCandidate(path) && states[path] == nil {
            guard let hash = hashes[path] ?? INSVDepthSidecar.knownContentHash(sourceURL: URL(fileURLWithPath: path)) else { continue }
            remember(path, hash: hash, duration: nil)
            states[path] = diskState(hash)
        }
    }

    /// An opened clip: learns its hash (reading the clip if it is not cached) and its duration, so the
    /// controls can show its depth state and the track list can name it. Starts nothing.
    func noteOpened(_ path: String, duration: Double) {
        guard Self.isDepthCandidate(path) else { return }
        Task {
            guard let hash = try? await hash(path) else { return }
            remember(path, hash: hash, duration: duration > 0 ? duration : nil)
            if !state(for: path).isActive { states[path] = diskState(hash) }
        }
    }

    /// Adds a clip; `first` (asked for while it plays) moves it to the front and pauses another job,
    /// which resumes after it.
    func enqueue(_ path: String, first: Bool = false) {
        guard isAvailable, Self.isDepthCandidate(path), state(for: path) != .ready else { return }
        if running?.path == path { return }
        queue.removeAll { $0 == path }
        if first { queue.insert(path, at: 0) } else { queue.append(path) }
        states[path] = .queued
        if first, let running, running.path != path {
            print("[depth] Pausing \(running.path) for \(path)")
            stopReasons[running.path] = .preempt
            running.process.terminate()  // its sidecar resumes later where it stopped
        }
        pump()
    }

    /// Stops a clip's depth where it is (or takes it out of the queue); its sidecar stays, to resume later.
    func pause(_ path: String) {
        queue.removeAll { $0 == path }
        if let running, running.path == path {
            stopReasons[path] = .pause
            running.process.terminate()
        } else {
            states[path] = hashes[path].map(diskState) ?? State.none
        }
    }

    /// Deletes a clip's depth track, stopping its generator first.
    func delete(clip path: String) async {
        guard let hash = try? await hash(path) else { return }
        await delete(hash: hash)
    }

    /// Deletes a depth track, stopping its generator first. Playback using it is told to let go
    /// (`willDelete`) before the files go.
    func delete(hash: String) async {
        let paths = Set(hashes.filter { $0.value == hash }.map(\.key))
        queue.removeAll { paths.contains($0) }
        if let running, paths.contains(running.path) {
            stopReasons[running.path] = .delete
            running.process.terminate()
            await withCheckedContinuation { stopWaiters[running.path, default: []].append($0) }
        }
        let url = sidecarURL(forHash: hash)
        willDelete.send(url)
        do {
            if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
            try? FileManager.default.removeItem(atPath: url.path + ".lock")
            print("[depth] Deleted \(url.lastPathComponent)")
        } catch {
            print("[depth] Could not delete \(url.path): \(error)")
        }
        for path in paths { states[path] = State.none }
        reloadTracks()
        pump()
    }

    /// Rereads the sidecars on disk for the track list.
    func reloadTracks() {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        tracks = names.filter { $0.hasSuffix(".insvdepth") }.map { name in
            let hash = String(name.dropLast(".insvdepth".count))
            let url = root.appendingPathComponent(name, isDirectory: true)
            let manifest = Self.manifest(url)
            return Track(hash: hash, url: url, clipPath: clips[hash]?.path, bytes: Self.directoryBytes(url) ?? 0,
                         complete: manifest?.isComplete ?? false, fraction: fraction(manifest, hash: hash))
        }.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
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
        remember(path, hash: hash, duration: nil)
        guard running == nil, queue.first == path else { pump(); return }
        let destination = sidecarURL(forHash: hash)
        if diskState(hash) == .ready { finish(path, .ready); return }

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
                Task { @MainActor in self?.progress(path, hash: hash, time: parts[0], duration: parts[1]) }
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
            Task { @MainActor in self?.ended(path, hash: hash, status: status, message: message) }
        }
        do {
            try process.run()
            running = (path, process)
            rateStart[path] = nil
            states[path] = .generating(fraction: fraction(Self.manifest(destination), hash: hash) ?? 0, secondsLeft: nil)
            print("[depth] Generating \(path) → \(destination.lastPathComponent)")
        } catch {
            finish(path, .failed(error.localizedDescription))
        }
    }

    private func progress(_ path: String, hash: String, time: Double, duration: Double) {
        guard running?.path == path, stopReasons[path] == nil else { return }
        if clips[hash]?.duration == nil { remember(path, hash: hash, duration: duration) }
        let now = Date()
        var left: Double?
        if let start = rateStart[path] {
            let rate = (time - start.time) / now.timeIntervalSince(start.wall)
            if rate > 0 { left = max(duration - time, 0) / rate }
        } else {
            rateStart[path] = (now, time)
        }
        let fraction = min(time / duration, 1)
        states[path] = .generating(fraction: fraction, secondsLeft: left)
        if let index = tracks.firstIndex(where: { $0.hash == hash }) {
            let track = tracks[index]
            tracks[index] = Track(hash: hash, url: track.url, clipPath: path, bytes: Self.directoryBytes(track.url) ?? track.bytes,
                                  complete: false, fraction: fraction)
        } else {
            reloadTracks()
        }
    }

    private func ended(_ path: String, hash: String, status: Int32, message: String) {
        running = nil
        rateStart[path] = nil
        let reason = stopReasons.removeValue(forKey: path)
        defer {
            for waiter in stopWaiters.removeValue(forKey: path) ?? [] { waiter.resume() }
        }
        switch reason {
        case .preempt:
            states[path] = .queued  // stays in the queue, behind the clip that displaced it
            reloadTracks()
            pump()
            return
        case .pause:
            print("[depth] Paused \(path)")
            states[path] = diskState(hash)
            reloadTracks()
            pump()
            return
        case .delete:
            return  // delete(hash:) finishes
        case nil:
            break
        }
        if status == 0, diskState(hash) == .ready {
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
        reloadTracks()
        pump()
    }

    private func hash(_ path: String) async throws -> String {
        if let known = hashes[path] { return known }
        let url = URL(fileURLWithPath: path)
        let value = try await Task.detached(priority: .utility) { try INSVDepthSidecar.cachedContentHash(sourceURL: url) }.value
        hashes[path] = value
        return value
    }

    /// Records which clip a hash came from (and its duration, for partial tracks' progress).
    private func remember(_ path: String, hash: String, duration: Double?) {
        hashes[path] = hash
        let old = clips[hash]
        let info = ClipInfo(path: path, duration: duration ?? old?.duration)
        guard old?.path != info.path || old?.duration != info.duration else { return }
        clips[hash] = info
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try? JSONEncoder().encode(clips).write(to: clipsURL, options: .atomic)
        if tracks.contains(where: { $0.hash == hash }) { reloadTracks() }
    }

    private func diskState(_ hash: String) -> State {
        guard let manifest = Self.manifest(sidecarURL(forHash: hash)) else { return .none }
        return manifest.isComplete ? .ready : .paused(fraction: fraction(manifest, hash: hash))
    }

    private func fraction(_ manifest: INSVDepthSidecar.Manifest?, hash: String) -> Double? {
        guard let manifest else { return nil }
        if manifest.isComplete { return 1 }
        guard let duration = clips[hash]?.duration, duration > 0, let last = manifest.frames.last else { return nil }
        return min(last.ptsSeconds / duration, 1)
    }

    private nonisolated static func manifest(_ directory: URL) -> INSVDepthSidecar.Manifest? {
        guard let data = try? Data(contentsOf: directory.appendingPathComponent("manifest.json")) else { return nil }
        return try? JSONDecoder().decode(INSVDepthSidecar.Manifest.self, from: data)
    }

    private nonisolated static func directoryBytes(_ directory: URL) -> Int64? {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return nil }
        return names.reduce(Int64(0)) { total, name in
            let size = (try? FileManager.default.attributesOfItem(atPath: directory.appendingPathComponent(name).path)[.size] as? NSNumber)?.int64Value
            return total + (size ?? 0)
        }
    }
}

extension Int64 {
    /// "370 MB", "2.1 GB".
    var depthSizeLabel: String { ByteCountFormatter.string(fromByteCount: self, countStyle: .file) }
}

/// "25 min", "1 h 10 min", "40 s".
func depthDurationLabel(_ seconds: Double) -> String {
    let s = Int(seconds.rounded())
    if s < 60 { return "\(max(s, 1)) s" }
    let minutes = (s + 30) / 60
    return minutes < 60 ? "\(minutes) min" : "\(minutes / 60) h \(minutes % 60) min"
}

/// The last error line a generator printed, written from pipe callbacks.
private final class LastLine: @unchecked Sendable {
    private let lock = NSLock()
    private var line = ""
    func set(_ value: String) { lock.withLock { line = value } }
    var value: String { lock.withLock { line } }
}
