#if canImport(DepthReprojectionCore)
import Compression
import Foundation
import Metal
import simd

actor INSVDepthReader {
    let atlasToBody: simd_quatf
    let manifest: INSVDepthSidecar.Manifest
    private let depth: FileHandle
    private let confidence: FileHandle

    init(directory: URL) throws {
        let manifest = try JSONDecoder().decode(INSVDepthSidecar.Manifest.self,
            from: Data(contentsOf: directory.appendingPathComponent("manifest.json")))
        let q = manifest.atlasToCameraQuaternionXYZW
        guard manifest.version == 1, manifest.projection == "equirectangular-right-up-backward",
              [INSVDepthSidecar.relativeInverseRange, INSVDepthSidecar.scaledInverseDepth].contains(manifest.valueFormat),
              manifest.valueFormat != INSVDepthSidecar.scaledInverseDepth || manifest.frames.allSatisfy({
                  $0.inverseDepthScale.map { $0.isFinite && $0 > 0 } ?? false }),
              manifest.tearThreshold.map({ $0.isFinite && $0 > 0 }) ?? true,
              manifest.confidenceFormat == "uint8-overlap-agreement", manifest.compression == "lzfse-per-frame",
              (1...4096).contains(manifest.width), (1...2048).contains(manifest.height),
              q.count == 4, q.allSatisfy(\.isFinite),
              abs(simd_length(SIMD4(q[0], q[1], q[2], q[3])) - 1) < 0.001,
              !manifest.frames.isEmpty, manifest.frames.allSatisfy({ $0.ptsSeconds.isFinite }),
              zip(manifest.frames, manifest.frames.dropFirst()).allSatisfy({ $0.ptsSeconds < $1.ptsSeconds }) else {
            throw INSVError.invalid("Unsupported or invalid spherical depth manifest")
        }
        self.manifest = manifest
        atlasToBody = simd_normalize(simd_quatf(ix: q[0], iy: q[1], iz: q[2], r: q[3]))
        depth = try FileHandle(forReadingFrom: directory.appendingPathComponent("depth.f16.lzfse"))
        confidence = try FileHandle(forReadingFrom: directory.appendingPathComponent("confidence.u8.lzfse"))
    }

    nonisolated func verifyRecording(_ recording: URL) async throws {
        let hashTask = Task.detached(priority: .utility) { try INSVDepthSidecar.cachedContentHash(sourceURL: recording) }
        let hash = try await withTaskCancellationHandler { try await hashTask.value } onCancel: { hashTask.cancel() }
        guard hash == manifest.videoSHA256 else { throw INSVError.invalid("Spherical depth belongs to a different recording") }
    }

    nonisolated func nearestFrame(to pts: Double, tolerance: Double) -> INSVDepthSidecar.Manifest.Frame? {
        let frames = manifest.frames
        let low = firstFrame(atOrAfter: pts)
        return [low - 1, low].filter(frames.indices.contains).map { frames[$0] }
            .filter { abs($0.ptsSeconds - pts) <= tolerance }
            .min { abs($0.ptsSeconds - pts) < abs($1.ptsSeconds - pts) }
    }

    nonisolated func following(_ frame: INSVDepthSidecar.Manifest.Frame) -> INSVDepthSidecar.Manifest.Frame? {
        let next = firstFrame(atOrAfter: frame.ptsSeconds) + 1
        return manifest.frames.indices.contains(next) ? manifest.frames[next] : nil
    }

    private nonisolated func firstFrame(atOrAfter pts: Double) -> Int {
        let frames = manifest.frames
        var low = 0
        var high = frames.count
        while low < high {
            let middle = low + (high - low) / 2
            if frames[middle].ptsSeconds < pts { low = middle + 1 } else { high = middle }
        }
        return low
    }

    struct Samples: Sendable {
        let width: Int
        let height: Int
        let depth: Data
        let confidence: Data

        func textures(on device: MTLDevice) throws -> (depth: MTLTexture, confidence: MTLTexture) {
            func upload(_ format: MTLPixelFormat, bytesPerPixel: Int, data: Data) throws -> MTLTexture {
                let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width, height: height, mipmapped: false)
                descriptor.storageMode = .shared
                descriptor.usage = .shaderRead
                guard let texture = device.makeTexture(descriptor: descriptor) else {
                    throw INSVError.invalid("Could not allocate a spherical depth texture")
                }
                data.withUnsafeBytes {
                    texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0,
                                    withBytes: $0.baseAddress!, bytesPerRow: width * bytesPerPixel)
                }
                return texture
            }
            return (try upload(.r16Float, bytesPerPixel: 2, data: depth),
                    try upload(.r8Unorm, bytesPerPixel: 1, data: confidence))
        }
    }

    func read(_ frame: INSVDepthSidecar.Manifest.Frame) throws -> Samples {
        let width = manifest.width, height = manifest.height
        try Task.checkCancellation()
        return Samples(width: width, height: height,
                       depth: try Self.read(frame.depth, file: depth, decodedBytes: width * height * 2),
                       confidence: try Self.read(frame.confidence, file: confidence, decodedBytes: width * height))
    }

    private static func read(_ block: INSVDepthSidecar.Block, file: FileHandle, decodedBytes: Int) throws -> Data {
        guard (1...(decodedBytes * 2 + 1024)).contains(block.bytes) else {
            throw INSVError.invalid("Invalid spherical depth block length")
        }
        try file.seek(toOffset: block.offset)
        guard let encoded = try file.read(upToCount: block.bytes), encoded.count == block.bytes else {
            throw INSVError.invalid("Truncated spherical depth block")
        }
        var decoded = Data(count: decodedBytes + 1)
        let count = decoded.withUnsafeMutableBytes { output in
            encoded.withUnsafeBytes { input in
                compression_decode_buffer(output.bindMemory(to: UInt8.self).baseAddress!, output.count,
                                          input.bindMemory(to: UInt8.self).baseAddress!, input.count, nil, COMPRESSION_LZFSE)
            }
        }
        guard count == decodedBytes else { throw INSVError.invalid("Unexpected decoded spherical depth size") }
        decoded.removeLast()
        return decoded
    }
}
#endif
