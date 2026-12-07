@preconcurrency import AVFoundation
import CoreGraphics
import CryptoKit
import ImageIO
import Metal
import QuartzCore
import simd
import UniformTypeIdentifiers

/// Offline depth build. The atlas is camera-fixed so its coordinates do not
/// depend on the stabilization mode or headset pose chosen during playback.
@MainActor
enum INSVDepthSidecar {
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
        let frames: [Frame]

        struct Frame: Codable, Sendable {
            let ptsSeconds: Double
            let depth: Block
            let confidence: Block
            let coverage: Double
            let overlapRMSBefore: Double
            let overlapRMSAfter: Double
        }
    }

    struct Block: Codable, Sendable {
        let offset: UInt64
        let bytes: Int

        static func append(_ data: Data, to file: FileHandle) throws -> Self {
            let compressed = try (data as NSData).compressed(using: .lzfse) as Data
            let block = Self(offset: try file.offset(), bytes: compressed.count)
            try file.write(contentsOf: compressed)
            return block
        }
    }

    static func generate(source: INSVPlayback, modelURL: URL, destination: URL, start: Double,
                         count: Int?, stride: Int, device: any MTLDevice) async throws {
        let manager = FileManager.default
        guard !manager.fileExists(atPath: destination.path) else {
            throw INSVError.invalid("Depth output already exists. Choose a new directory")
        }
        let parent = destination.deletingLastPathComponent()
        let staging = parent.appendingPathComponent(".insv-depth-\(UUID().uuidString)", isDirectory: true)
        try manager.createDirectory(at: staging, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: staging) }

        // Hash the original on disk once. Sidecars can be matched after renaming,
        // and a different model package cannot silently reuse these predictions.
        let sourceURL = source.metadata.url
        let identity = Task.detached(priority: .utility) {
            let video = try contentHash(sourceURL: sourceURL)
            let model = try contentHash(sourceURL: modelURL)
            return (video, model)
        }
        defer { identity.cancel() }
        let inference = try await INSVDepthInference(modelURL: modelURL, device: device, computeUnits: .cpuAndNeuralEngine)
        let views = INSVDepthView.cube(aspect: Float(inference.width) / Float(inference.height))
        let renderer = try INSVRenderer(device: device, pixelFormat: .bgra8Unorm)
        let atlasToCamera = simd_float3x3(INSVMotion.a1Mounting) * simd_float3x3(diagonal: SIMD3(1, -1, -1))
        let atlasRotation = simd_quatf(atlasToCamera).vector
        let width = 1024
        let height = 512
        let interval = source.frameInterval
        let seekTime = min(start, max(0, source.duration.seconds - 0.5 * interval))
        _ = source.decoder.request(time: seekTime, seeking: true)
        let first = try await frame(source, at: seekTime, after: -.infinity)

        let depthFile = try openOutput("depth.f16.lzfse", in: staging)
        let confidenceFile = try openOutput("confidence.u8.lzfse", in: staging)
        defer { try? depthFile.close(); try? confidenceFile.close() }
        let step = interval * Double(stride)
        var frames: [Manifest.Frame] = []
        let started = CACurrentMediaTime()

        while frames.count < (count ?? Int.max) {
            let target = first.time + Double(frames.count) * step
            if target >= source.duration.seconds - 0.2 * interval { break }
            try Task.checkCancellation()
            let frameStarted = CACurrentMediaTime()
            let pair = if let previous = frames.last?.ptsSeconds {
                try await frame(source, at: target, after: previous)
            } else { first }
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
            if frames.isEmpty {
                try writeGrayPNG(atlas.values.map { UInt8((255 * $0).rounded()) }, width: width, height: height,
                                 output: staging.appendingPathComponent("preview-depth.png"))
                try writeGrayPNG(atlas.confidence, width: width, height: height,
                                 output: staging.appendingPathComponent("preview-confidence.png"))
            }
            let entry = Manifest.Frame(ptsSeconds: pair.time, depth: depth, confidence: confidence, coverage: atlas.coverage,
                                       overlapRMSBefore: atlas.overlapRMSBefore, overlapRMSAfter: atlas.overlapRMSAfter)
            frames.append(entry)
            if frames.count == 1 || frames.count.isMultiple(of: 10) || frames.count == count {
                print(String(format: "Depth frame %d PTS %.6f s, coverage %.2f%%, overlap RMS %.4f → %.4f, %.0f ms",
                    frames.count, pair.time, entry.coverage * 100, entry.overlapRMSBefore, entry.overlapRMSAfter,
                    (CACurrentMediaTime() - frameStarted) * 1000))
            }
        }
        guard !frames.isEmpty else { throw INSVError.invalid("No usable video frames in the requested range") }
        try depthFile.close()
        try confidenceFile.close()
        let (videoHash, modelHash) = try await identity.value
        let manifest = Manifest(version: 1, projection: "equirectangular-right-up-backward",
            atlasToCameraQuaternionXYZW: [atlasRotation.x, atlasRotation.y, atlasRotation.z, atlasRotation.w],
            valueFormat: "float16le-frame-relative-inverse-range", confidenceFormat: "uint8-overlap-agreement",
            compression: "lzfse-per-frame", width: width, height: height, videoSHA256: videoHash,
            modelName: modelURL.lastPathComponent, modelSHA256: modelHash, sourceFrameStride: stride, frames: frames)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(manifest).write(to: staging.appendingPathComponent("manifest.json"), options: .atomic)
        try manager.moveItem(at: staging, to: destination)
        print(String(format: "Wrote %d spherical depth frames in %.2f s", frames.count, CACurrentMediaTime() - started))
    }

    private static func frame(_ source: INSVPlayback, at target: Double, after previous: Double) async throws -> INSVFramePair {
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

    private static func writeGrayPNG(_ pixels: [UInt8], width: Int, height: Int, output: URL) throws {
        guard let provider = CGDataProvider(data: Data(pixels) as CFData),
              let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 8,
                  bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                  provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent),
              let destination = CGImageDestinationCreateWithURL(output as CFURL, UTType.png.identifier as CFString, 1, nil)
        else { throw INSVError.invalid("Could not create spherical depth preview") }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw INSVError.invalid("Could not write spherical depth preview") }
    }
}
