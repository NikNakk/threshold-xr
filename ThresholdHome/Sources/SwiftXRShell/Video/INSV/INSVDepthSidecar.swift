@preconcurrency import AVFoundation
import CoreGraphics
import CryptoKit
#if canImport(DepthReprojectionCore)
import DepthReprojectionCore
#endif
import ImageIO
import Metal
import QuartzCore
import simd
import UniformTypeIdentifiers

/// Offline depth build. The atlas is camera-fixed so its coordinates do not
/// depend on the stabilization mode or headset pose chosen during playback.
@MainActor
enum INSVDepthSidecar {
    /// Stored values times the frame's `inverseDepthScale` give inverse depth per metre. DA360 sidecars
    /// written here store the model's raw disparity, so a later scale-track pass rewrites only the manifest.
    nonisolated static let scaledInverseDepth = "float16le-inverse-depth-frame-scaled"
    /// Earlier sidecars: values in 0...1, given metric meaning by THRESHOLD_INSV_DEPTH_SCALE and _OFFSET.
    nonisolated static let relativeInverseRange = "float16le-frame-relative-inverse-range"
    /// Model depth blurs edges into ramps of two or three texels; 0.06, the engine default for exact
    /// depth, tears them into fragments (depth project, docs/04-results.md section 41).
    nonisolated static let modelTearThreshold: Float = 0.18
    /// DA360's raw disparity units per inverse metre on the coast clip's first 15 s. Only a provisional
    /// scale: other clips differ up to 30×, and the scale track replaces it per frame.
    nonisolated static let provisionalDA360Units: Float = 5100

    struct Manifest: Codable, Sendable {
        let version: Int
        let projection: String
        let atlasToCameraQuaternionXYZW: [Float]
        let valueFormat: String
        let confidenceFormat: String
        let compression: String
        let width: Int
        let height: Int
        let videoSHA256: String
        let modelName: String
        let modelSHA256: String
        let sourceFrameStride: Int
        /// Ingest tear threshold suited to this depth; nil in sidecars written before it was recorded.
        var tearThreshold: Float?
        /// False while frames are still being added; nil in sidecars written before partial output.
        var complete: Bool?
        /// How the per-frame scales were fitted, once `INSVScaleTrack` has run.
        var scaleTrack: ScaleTrackSummary?
        var frames: [Frame]

        struct Frame: Codable, Sendable {
            let ptsSeconds: Double
            let depth: Block
            let confidence: Block
            let coverage: Double
            let overlapRMSBefore: Double
            let overlapRMSAfter: Double
            /// Multiplies stored values into inverse metres (`scaledInverseDepth` sidecars only).
            var inverseDepthScale: Float?
        }

        var isComplete: Bool { complete ?? true }
    }

    struct ScaleTrackSummary: Codable, Sendable {
        let samples: Int
        let sampleStride: Int
        let gpsRows: Int
        let gpsDownweighted: Int
        let relativeRows: Int
        let relativeDownweighted: Int
        let minimumScale: Double
        let maximumScale: Double
    }

    struct Block: Codable, Sendable {
        let offset: UInt64
        let bytes: Int

        var end: UInt64 { offset + UInt64(bytes) }

        static func append(_ data: Data, to file: FileHandle) throws -> Self {
            let compressed = try (data as NSData).compressed(using: .lzfse) as Data
            let block = Self(offset: try file.offset(), bytes: compressed.count)
            try file.write(contentsOf: compressed)
            return block
        }
    }

    /// Writes depth for `source` into `destination`, which playback can open while it grows: data is
    /// appended first and the manifest rewritten after it every couple of seconds, so every listed
    /// frame is on disk. A destination left incomplete by an interrupted run is resumed after its last
    /// frame, if it was made from the same recording, model and stride.
    ///
    /// A model with a 2:1 input is taken as panoramic (DA360): one prediction per frame of the camera-fixed
    /// panorama, raw disparity stored with `provisionalDA360Units`. Other models run on six cube views
    /// stitched into the panorama, normalised per frame as before.
    static func generate(source: INSVPlayback, modelURL: URL, destination: URL, start: Double,
                         count: Int?, stride: Int, device: any MTLDevice) async throws {
        let manager = FileManager.default
        let sourceURL = source.metadata.url
        // One writer per sidecar: a second generator (say, one the app started and one by hand) fails here.
        let lockPath = destination.deletingLastPathComponent().appendingPathComponent(destination.lastPathComponent + ".lock").path
        try manager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        let lock = open(lockPath, O_CREAT | O_RDWR, 0o644)
        guard lock >= 0, flock(lock, LOCK_EX | LOCK_NB) == 0 else {
            if lock >= 0 { close(lock) }
            throw INSVError.invalid("\(inUseMessage): \(destination.path)")
        }
        defer { flock(lock, LOCK_UN); close(lock) }
        let inference = try await INSVDepthInference(modelURL: modelURL, device: device, computeUnits: .cpuAndNeuralEngine)
        let panoramic = inference.width == 2 * inference.height
        let renderer = try INSVRenderer(device: device, pixelFormat: .bgra8Unorm)
        let atlasToCamera = simd_float3x3(INSVMotion.a1Mounting) * simd_float3x3(diagonal: SIMD3(1, -1, -1))
        let atlasRotation = simd_quatf(atlasToCamera).vector
        let width = 1024
        let height = 512
        let interval = source.frameInterval
        let step = interval * Double(stride)

        // Either resume an interrupted run or start a new directory.
        var frames: [Manifest.Frame] = []
        let identity = HashBox()
        let depthFile: FileHandle, confidenceFile: FileHandle
        if manager.fileExists(atPath: destination.appendingPathComponent("manifest.json").path) {
            let previous = try JSONDecoder().decode(Manifest.self,
                from: Data(contentsOf: destination.appendingPathComponent("manifest.json")))
            guard !previous.isComplete else { throw INSVError.invalid("Depth output is already complete") }
            print("Checking the recording and model of the incomplete depth output")
            let video = try await Task.detached(priority: .utility) { try cachedContentHash(sourceURL: sourceURL) }.value
            let model = try await Task.detached(priority: .utility) { try contentHash(sourceURL: modelURL) }.value
            guard previous.videoSHA256 == video, previous.modelSHA256 == model, previous.sourceFrameStride == stride,
                  previous.width == width, previous.height == height,
                  previous.valueFormat == (panoramic ? scaledInverseDepth : relativeInverseRange) else {
                throw INSVError.invalid("The incomplete depth output was made from another recording, model or stride")
            }
            identity.value = (video, model)
            frames = previous.frames
            depthFile = try FileHandle(forUpdating: destination.appendingPathComponent("depth.f16.lzfse"))
            confidenceFile = try FileHandle(forUpdating: destination.appendingPathComponent("confidence.u8.lzfse"))
            // Drop anything written after the last listed frame.
            try depthFile.truncate(atOffset: frames.last?.depth.end ?? 0)
            try confidenceFile.truncate(atOffset: frames.last?.confidence.end ?? 0)
            try depthFile.seekToEnd()
            try confidenceFile.seekToEnd()
            print("Resuming after \(frames.count) frames")
        } else {
            // A run stopped before its first manifest (written once hashing finishes) leaves only data files.
            let leftover: Set<String> = ["depth.f16.lzfse", "confidence.u8.lzfse"]
            let existing = manager.fileExists(atPath: destination.path)
                ? try Set(manager.contentsOfDirectory(atPath: destination.path)) : []
            guard existing.isSubset(of: leftover) else {
                throw INSVError.invalid("Depth output directory exists and is not an incomplete sidecar. Choose a new directory")
            }
            try manager.createDirectory(at: destination, withIntermediateDirectories: true)
            depthFile = try openOutput("depth.f16.lzfse", in: destination)
            confidenceFile = try openOutput("confidence.u8.lzfse", in: destination)
        }
        defer { try? depthFile.close(); try? confidenceFile.close() }

        // Hash the original on disk once, alongside inference. Sidecars can be matched after renaming,
        // and a different model package cannot silently reuse these predictions.
        let hashing = identity.value != nil ? nil : Task.detached(priority: .utility) {
            (video: try cachedContentHash(sourceURL: sourceURL), model: try contentHash(sourceURL: modelURL))
        }
        defer { hashing?.cancel() }
        if let hashing { Task { identity.value = try? await hashing.value } }

        func manifest(complete: Bool) -> Manifest? {
            guard let hashes = identity.value else { return nil }
            return Manifest(version: 1, projection: "equirectangular-right-up-backward",
                atlasToCameraQuaternionXYZW: [atlasRotation.x, atlasRotation.y, atlasRotation.z, atlasRotation.w],
                valueFormat: panoramic ? scaledInverseDepth : relativeInverseRange,
                confidenceFormat: "uint8-overlap-agreement", compression: "lzfse-per-frame", width: width, height: height,
                videoSHA256: hashes.video, modelName: modelURL.lastPathComponent, modelSHA256: hashes.model,
                sourceFrameStride: stride, tearThreshold: modelTearThreshold, complete: complete, scaleTrack: nil, frames: frames)
        }
        func write(_ manifest: Manifest) throws {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(manifest).write(to: destination.appendingPathComponent("manifest.json"), options: .atomic)
        }

        func depthTexture(_ half: Data) throws -> any MTLTexture {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r16Float, width: width, height: height, mipmapped: false)
            descriptor.storageMode = .shared
            descriptor.usage = .shaderRead
            guard let texture = device.makeTexture(descriptor: descriptor) else { throw INSVError.invalid("Could not allocate depth") }
            half.withUnsafeBytes {
                texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: $0.baseAddress!, bytesPerRow: width * 2)
            }
            return texture
        }

        let views = INSVDepthView.cube(aspect: Float(inference.width) / Float(inference.height))
        let firstTarget = frames.last.map { $0.ptsSeconds + step } ?? min(start, max(0, source.duration.seconds - 0.5 * interval))
        let resumed = frames.count
        var origin: Double?
        var previous = frames.last?.ptsSeconds ?? -.infinity

        // The metric scale track, measured as depth arrives (DA360 only; needs the recording's GPS).
        #if canImport(DepthReprojectionCore)
        let live = panoramic ? INSVScaleTrack.Live.make(source: source, atlasToBody: simd_quatf(atlasToCamera),
                                                        sampleStride: INSVScaleTrack.defaultSampleStride, device: device) : nil
        let samplesURL = destination.appendingPathComponent(INSVScaleTrack.samplesFile)
        var seekTarget = firstTarget
        if let live, !frames.isEmpty {
            // Resuming: restore the saved samples, or measure the listed frames again, then re-add the
            // last two sample frames so the next sample has its neighbours.
            let sampleFrames = Swift.stride(from: 0, to: frames.count, by: live.sampleStride).map { frames[$0] }
            let saved = (try? Data(contentsOf: samplesURL)).flatMap { try? JSONDecoder().decode([ScaleTrackSample].self, from: $0) }
            let reAdd = saved != nil ? Array(sampleFrames.suffix(2)) : sampleFrames
            if let saved { live.restore(saved, frameTimes: sampleFrames.map(\.ptsSeconds)) }
            print(saved != nil ? "Restored \(saved!.count) scale-track samples" : "Measuring the scale track of the listed frames")
            let depthReader = try INSVDepthReader(directory: destination)
            seekTarget = reAdd.first?.ptsSeconds ?? firstTarget
            _ = source.decoder.request(time: seekTarget, seeking: true)
            var last = -Double.infinity
            for (k, entry) in reAdd.enumerated() {
                let pair = try await frame(source, at: entry.ptsSeconds, after: last)
                last = pair.time
                let depth = try await depthReader.read(entry).textures(on: device).depth
                try await live.add(pair, depth: depth, replacing: saved != nil ? sampleFrames.count - reAdd.count + k : nil)
            }
            previous = max(previous, last)
        } else {
            _ = source.decoder.request(time: seekTarget, seeking: true)
        }
        func track(_ manifest: inout Manifest) throws {
            guard let live, let result = live.fit() else { return }
            INSVScaleTrack.apply(result, to: &manifest)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(live.samples).write(to: samplesURL, options: .atomic)
        }
        #else
        _ = source.decoder.request(time: firstTarget, seeking: true)
        func track(_ manifest: inout Manifest) throws {}
        #endif
        let started = CACurrentMediaTime()
        var checkpoint = started

        while frames.count - resumed < (count ?? Int.max) {
            let target = origin.map { $0 + Double(frames.count - resumed) * step } ?? firstTarget
            if target >= source.duration.seconds - 0.2 * interval { break }
            try Task.checkCancellation()
            let frameStarted = CACurrentMediaTime()
            let pair = try await frame(source, at: target, after: previous)
            if origin == nil { origin = pair.time }
            let entry: Manifest.Frame
            var storedDepth: Data?
            if panoramic {
                // One camera-fixed panorama, as tools/da360_sidecar.py got it from --export-da360-insv.
                let depth = try await inference.predict(pair: pair, calibration: source.calibration, renderer: renderer,
                                                        viewToBody: atlasToCamera, fov: .zero, panorama: true)
                let raw = try depth.copyValues()
                let values = resample(raw, width: depth.texture.width, height: depth.texture.height,
                                      toWidth: width, toHeight: height)
                guard values.allSatisfy({ $0.isFinite && $0 > 0 }) else {
                    throw INSVError.invalid(String(format: "DA360 gave invalid disparity at %.6f s", pair.time))
                }
                let half = values.map { Float16(min($0, 65000)).bitPattern.littleEndian }
                storedDepth = half.withUnsafeBytes { Data($0) }
                let block = try Block.append(storedDepth!, to: depthFile)
                let confidence = try Block.append(Data(repeating: 255, count: width * height), to: confidenceFile)
                entry = Manifest.Frame(ptsSeconds: pair.time, depth: block, confidence: confidence, coverage: 1,
                                       overlapRMSBefore: 0, overlapRMSAfter: 0,
                                       inverseDepthScale: 1 / provisionalDA360Units)
            } else {
                var predictions: [INSVPerspectiveDepth] = []
                for view in views {
                    try Task.checkCancellation()
                    let depth = try await inference.predict(pair: pair, calibration: source.calibration, renderer: renderer,
                        viewToBody: atlasToCamera * view.viewToSphere, fov: view.fov)
                    predictions.append(INSVPerspectiveDepth(view: view, width: depth.texture.width,
                                                           height: depth.texture.height, values: try depth.copyValues()))
                }
                let atlas = try INSVSphericalDepth.stitch(predictions, width: width, height: height)
                let depth = try Block.append(atlas.littleEndianFloat16(), to: depthFile)
                let confidence = try Block.append(Data(atlas.confidence), to: confidenceFile)
                entry = Manifest.Frame(ptsSeconds: pair.time, depth: depth, confidence: confidence, coverage: atlas.coverage,
                                       overlapRMSBefore: atlas.overlapRMSBefore, overlapRMSAfter: atlas.overlapRMSAfter)
            }
            frames.append(entry)
            previous = pair.time
            #if canImport(DepthReprojectionCore)
            if let live, let storedDepth, (frames.count - 1).isMultiple(of: live.sampleStride) {
                try await live.add(pair, depth: try depthTexture(storedDepth))
            }
            #endif
            let done = frames.count - resumed
            if done == 1 || done.isMultiple(of: 50) || done == count {
                print(String(format: "Depth frame %d PTS %.6f s, coverage %.2f%%, %.0f ms", frames.count, pair.time,
                             entry.coverage * 100, (CACurrentMediaTime() - frameStarted) * 1000))
            }
            if CACurrentMediaTime() - checkpoint > 2, var partial = manifest(complete: false) {
                try depthFile.synchronize()
                try confidenceFile.synchronize()
                try track(&partial)
                try write(partial)
                reportProgress(pair.time, of: source.duration.seconds)
                checkpoint = CACurrentMediaTime()
            }
        }
        guard !frames.isEmpty else { throw INSVError.invalid("No usable video frames in the requested range") }
        try depthFile.synchronize()
        try confidenceFile.synchronize()
        if identity.value == nil, let hashing { identity.value = try await hashing.value }
        // Only a run that reached the end of the clip is complete; a shorter range can be resumed.
        let reachedEnd = (frames.last!.ptsSeconds + step) >= source.duration.seconds - 0.2 * interval
        var final = manifest(complete: reachedEnd)!
        try track(&final)
        try write(final)
        reportProgress(frames.last!.ptsSeconds, of: source.duration.seconds)
        let added = frames.count - resumed
        #if canImport(DepthReprojectionCore)
        if let live, let summary = final.scaleTrack {
            print(String(format: "Scale track: %d samples, %d GPS, s %.0f–%.0f; measuring took %.1f s",
                         summary.samples, summary.gpsRows, summary.minimumScale, summary.maximumScale, live.measureSeconds))
        }
        #endif
        print(String(format: "Wrote %d spherical depth frames in %.2f s (%.1f per second)%@", added,
                     CACurrentMediaTime() - started, Double(added) / (CACurrentMediaTime() - started),
                     reachedEnd ? "" : "; incomplete, run again to continue"))
    }

    nonisolated static let inUseMessage = "Another process is writing this depth"

    /// A line for a parent process (INSVDepthLibrary), flushed at once. When that parent has quit, the
    /// write fails with SIGPIPE and ends this generator, which a later run resumes.
    private static func reportProgress(_ time: Double, of duration: Double) {
        print(String(format: "Progress %.3f %.3f", time, duration))
        fflush(stdout)
    }

    private final class HashBox { var value: (video: String, model: String)? }

    /// Bilinear resample with pixel centres aligned (OpenCV's INTER_LINEAR, which the Python sidecar used).
    nonisolated static func resample(_ values: [Float], width: Int, height: Int, toWidth: Int, toHeight: Int) -> [Float] {
        var out = [Float](repeating: 0, count: toWidth * toHeight)
        let sx = Float(width) / Float(toWidth), sy = Float(height) / Float(toHeight)
        for y in 0..<toHeight {
            let fy = max(0, (Float(y) + 0.5) * sy - 0.5)
            let y0 = min(Int(fy), height - 1), y1 = min(y0 + 1, height - 1), wy = fy - Float(y0)
            for x in 0..<toWidth {
                let fx = max(0, (Float(x) + 0.5) * sx - 0.5)
                let x0 = min(Int(fx), width - 1), x1 = min(x0 + 1, width - 1), wx = fx - Float(x0)
                let top = values[y0 * width + x0] * (1 - wx) + values[y0 * width + x1] * wx
                let bottom = values[y1 * width + x0] * (1 - wx) + values[y1 * width + x1] * wx
                out[y * toWidth + x] = top * (1 - wy) + bottom * wy
            }
        }
        return out
    }

    static func frame(_ source: INSVPlayback, at target: Double, after previous: Double) async throws -> INSVFramePair {
        let deadline = CACurrentMediaTime() + 15
        let tolerance = source.frameInterval * (previous.isFinite ? 0.5 : 1.1)
        while CACurrentMediaTime() < deadline {
            if let failure = source.decoder.failure { throw INSVError.invalid(failure) }
            if let pair = source.decoder.request(time: target),
               pair.time > previous, abs(pair.time - target) <= tolerance {
                return pair
            }
            try await Task.sleep(for: .milliseconds(3))
        }
        throw INSVError.invalid("Could not get a distinct synchronized frame near \(target) s")
    }

    private static func openOutput(_ name: String, in folder: URL) throws -> FileHandle {
        let file = folder.appendingPathComponent(name)
        guard FileManager.default.createFile(atPath: file.path, contents: nil) else {
            throw INSVError.invalid("Could not create \(name)")
        }
        return try FileHandle(forWritingTo: file)
    }

    /// `contentHash` of a recording, remembered by path, size and modification time in the user's
    /// caches, so reopening or resuming depth for a large file does not reread all of it (about 25 s
    /// for a 1.7 GB A1 original on an external drive). Directories (model packages) are not cached.
    /// The cached hash of a recording, if it is cached and the file is unchanged; never reads the file.
    nonisolated static func knownContentHash(sourceURL: URL) -> String? {
        let url = sourceURL.standardizedFileURL.resolvingSymlinksInPath()
        guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
              let size = values.fileSize, let modified = values.contentModificationDate,
              let data = try? Data(contentsOf: hashCacheURL),
              let entries = try? JSONDecoder().decode([String: HashCacheEntry].self, from: data),
              let entry = entries[url.path], entry.size == size, entry.modified == modified.timeIntervalSince1970 else { return nil }
        return entry.sha256
    }

    private struct HashCacheEntry: Codable { let size: Int; let modified: Double; let sha256: String }
    private nonisolated static var hashCacheURL: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SwiftXRShell", isDirectory: true).appendingPathComponent("content-hashes.json")
    }

    nonisolated static func cachedContentHash(sourceURL: URL) throws -> String {
        let url = sourceURL.standardizedFileURL.resolvingSymlinksInPath()
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey])
        guard values.isRegularFile == true, let size = values.fileSize, let modified = values.contentModificationDate else {
            return try contentHash(sourceURL: url)
        }
        typealias Entry = HashCacheEntry
        let cache = hashCacheURL
        func load() -> [String: Entry] {
            (try? JSONDecoder().decode([String: Entry].self, from: Data(contentsOf: cache))) ?? [:]
        }
        if let entry = load()[url.path], entry.size == size, entry.modified == modified.timeIntervalSince1970 {
            return entry.sha256
        }
        let hash = try contentHash(sourceURL: url)
        // Reread just before writing, so entries other processes added meanwhile are kept.
        var entries = load()
        entries[url.path] = Entry(size: size, modified: modified.timeIntervalSince1970, sha256: hash)
        try? FileManager.default.createDirectory(at: cache.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(entries).write(to: cache, options: .atomic)
        return hash
    }

    nonisolated static func contentHash(sourceURL: URL) throws -> String {
        let url = sourceURL.standardizedFileURL
        let isDirectory = try url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true
        var hash = SHA256()
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .fileSizeKey]
        let files: [URL]
        if isDirectory {
            guard let listing = FileManager.default.enumerator(at: url, includingPropertiesForKeys: Array(keys),
                                                                options: [.skipsHiddenFiles]) else {
                throw INSVError.invalid("Could not enumerate the depth model package")
            }
            files = try listing.compactMap { object -> URL? in
                guard let file = object as? URL,
                      try file.resourceValues(forKeys: keys).isRegularFile == true else { return nil }
                return file
            }.sorted { $0.path < $1.path }
        } else {
            files = [url]
        }
        for file in files {
            if isDirectory {
                let size = try file.resourceValues(forKeys: keys).fileSize ?? 0
                let relativePath = String(file.path.dropFirst(url.path.count + 1))
                hash.update(data: Data("\(relativePath)\u{0}\(size)\u{0}".utf8))
            }
            let handle = try FileHandle(forReadingFrom: file)
            defer { try? handle.close() }
            while let bytes = try handle.read(upToCount: 4 << 20), !bytes.isEmpty {
                try Task.checkCancellation()
                hash.update(data: bytes)
            }
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
