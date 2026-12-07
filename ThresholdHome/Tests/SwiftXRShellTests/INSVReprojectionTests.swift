#if canImport(DepthReprojectionCore)
import Foundation
import simd
import Testing
@testable import SwiftXRShell

@MainActor
struct INSVReprojectionTests {
    @Test func physicalOrientationConvertsBothCameraAndWorldAxes() {
        let q = simd_quatf(angle: 0.68, axis: simd_normalize(SIMD3<Float>(1, 2, -3)))
        let c = simd_quatf(ix: 1, iy: 0, iz: 0, r: 0)
        let ray = SIMD3<Float>(0.2, -0.4, -1)
        #expect(simd_length(INSVReprojection.engineOrientation(q).act(ray) - c.act(q.act(c.inverse.act(ray)))) < 1e-6)
    }

    @Test func sidecarMatchesPresentationTimeAndDecodesExactBlocks() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let depth = Data([0, 0x38, 0, 0x3c])
        let confidence = Data([2, 255])
        func write(_ bytes: Data, name: String) throws -> INSVDepthSidecar.Block {
            let url = directory.appendingPathComponent(name)
            try Data().write(to: url)
            let file = try FileHandle(forWritingTo: url)
            defer { try? file.close() }
            return try INSVDepthSidecar.Block.append(bytes, to: file)
        }
        let d = try write(depth, name: "depth.f16.lzfse")
        let c = try write(confidence, name: "confidence.u8.lzfse")
        let frames = [1.0, 1.1].map { pts in
            INSVDepthSidecar.Manifest.Frame(ptsSeconds: pts, depth: d, confidence: c,
                                            coverage: 1, overlapRMSBefore: 0, overlapRMSAfter: 0)
        }
        let manifest = INSVDepthSidecar.Manifest(version: 1, projection: "equirectangular-right-up-backward",
            atlasToCameraQuaternionXYZW: [0, 0, 0, 1], valueFormat: "float16le-frame-relative-inverse-range",
            confidenceFormat: "uint8-overlap-agreement", compression: "lzfse-per-frame", width: 2, height: 1,
            videoSHA256: "", modelName: "", modelSHA256: "", sourceFrameStride: 1, frames: frames)
        try JSONEncoder().encode(manifest).write(to: directory.appendingPathComponent("manifest.json"))
        let reader = try INSVDepthReader(directory: directory)
        let entry = try #require(reader.nearestFrame(to: 1.011, tolerance: 0.015))
        #expect(entry.ptsSeconds == 1.0)
        #expect(reader.nearestFrame(to: 1.05, tolerance: 0.015) == nil)
        #expect(reader.following(entry)?.ptsSeconds == 1.1)
        let samples = try await reader.read(entry)
        #expect(samples.depth == depth)
        #expect(samples.confidence == confidence)
    }
}
#endif
