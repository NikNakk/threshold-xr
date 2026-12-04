import Foundation
import simd
import Testing
@testable import SwiftXRShell

struct INSVSphericalDepthTests {
    @Test func overlappingViewsCoverTheSphereIncludingCubeCorners() throws {
        let views = INSVDepthView.cube(aspect: 518 / 392)
        let axes: [SIMD3<Float>] = [
            SIMD3(0, 0, -1), SIMD3(1, 0, 0), SIMD3(0, 0, 1),
            SIMD3(-1, 0, 0), SIMD3(0, 1, 0), SIMD3(0, -1, 0),
        ]
        for (axis, view) in zip(axes, views) {
            let projection = try #require(view.projection(of: axis))
            #expect(projection.uv == SIMD2(repeating: 0.5))
            #expect(projection.cosAngle == 1)
        }
        for x: Float in [-1, 1] {
            for y: Float in [-1, 1] {
                for z: Float in [-1, 1] {
                    let corner = simd_normalize(SIMD3(x, y, z))
                    #expect(views.count { $0.projection(of: corner) != nil } >= 2)
                }
            }
        }
        let start = INSVDepthView.direction(u: 0, v: 0.5)
        let end = INSVDepthView.direction(u: 1, v: 0.5)
        #expect(simd_distance(start, end) < 1e-6)
        #expect(simd_distance(INSVDepthView.direction(u: 0.5, v: 0), SIMD3(0, 1, 0)) < 1e-6)
    }

    @Test func reducesOverlapErrorAndWritesFiniteLittleEndianInverseRange() throws {
        let views = INSVDepthView.cube(aspect: 1.25)
        let side = 48
        let predictions = views.enumerated().map { index, view in
            let values = (0..<(side * side)).map { pixel in
                let u = (Float(pixel % side) + 0.5) / Float(side)
                let v = (Float(pixel / side) + 0.5) / Float(side)
                let local = simd_normalize(SIMD3((2 * u - 1) * view.fov.y, (1 - 2 * v) * view.fov.w, -1))
                let ray = view.viewToSphere * local
                let inverseRange = 0.8 + simd_dot(ray, SIMD3<Float>(0.25, -0.3, 0.2))
                return (1 + 0.1 * Float(index)) * (inverseRange / -local.z) + 0.2 * Float(index)
            }
            return INSVPerspectiveDepth(view: view, width: side, height: side, values: values)
        }
        let atlas = try INSVSphericalDepth.stitch(predictions, width: 96, height: 48)
        #expect(atlas.coverage == 1)
        #expect(atlas.overlapRMSAfter < atlas.overlapRMSBefore * 0.85)
        #expect(atlas.values.allSatisfy { (0...1).contains($0) })
        let bytes = atlas.littleEndianFloat16()
        #expect(bytes.count == 96 * 48 * 2)
        let index = 96 * 24 + 24
        let bits = UInt16(bytes[index * 2]) | UInt16(bytes[index * 2 + 1]) << 8
        #expect(Float16(bitPattern: bits) == Float16(atlas.values[index]))
        #expect(atlas.confidence.count == 96 * 48)
    }

    @Test func compressedBlocksCanBeReadOutOfOrder() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try Data().write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let writer = try FileHandle(forWritingTo: url)
        let first = Data(repeating: 17, count: 16384)
        let second = Data((0..<4096).map { UInt8(truncatingIfNeeded: $0) })
        let a = try INSVDepthSidecar.Block.append(first, to: writer)
        let b = try INSVDepthSidecar.Block.append(second, to: writer)
        try writer.close()
        #expect(a.offset == 0)
        #expect(b.offset == UInt64(a.bytes))
        let encoded = try Data(contentsOf: url)
        func decode(_ block: INSVDepthSidecar.Block) throws -> Data {
            let start = Int(block.offset)
            let packed = encoded.subdata(in: start..<(start + block.bytes))
            return try (packed as NSData).decompressed(using: .lzfse) as Data
        }
        #expect(try decode(b) == second)
        #expect(try decode(a) == first)
    }

    @Test func flatPredictionsYieldZeroConfidence() throws {
        let predictions = INSVDepthView.cube(aspect: 1).map {
            INSVPerspectiveDepth(view: $0, width: 2, height: 2, values: [1, 1, 1, 1])
        }
        let atlas = try INSVSphericalDepth.stitch(predictions, width: 32, height: 16)
        #expect(atlas.coverage == 0)
        #expect(atlas.values.allSatisfy { $0 == 0 })
    }
}
