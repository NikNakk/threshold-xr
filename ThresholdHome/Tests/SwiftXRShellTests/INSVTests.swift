import CoreMedia
import CoreVideo
import Foundation
import Metal
import SwiftXR
import simd
import Testing
@testable import SwiftXRShell

struct INSVTests {
    private let legacy = "2_500_500_500_0_0_90_500_1500_500_0_0_90_2000_1000_1024"

    @Test func readsCalibratedCentresAndOpposedLensAxes() throws {
        let calibration = try #require(INSVCalibration(legacy))
        #expect(calibration.version == 1)
        #expect(calibration.lenses[0].centre == SIMD2<Float>(0.5, 0.5))
        #expect(calibration.lenses[1].centre == SIMD2<Float>(0.5, 0.5))
        let forward = SIMD3<Float>(0, 0, 1)
        #expect(simd_distance(calibration.lenses[0].bodyToLens.act(forward), forward) < 1e-5)
        #expect(simd_distance(calibration.lenses[1].bodyToLens.act(-forward), forward) < 1e-5)
        #expect(abs(calibration.lenses[0].radial.x * (96 * .pi / 180) - 0.5) < 1e-6)
        #expect(INSVCalibration(legacy.replacingOccurrences(of: "_500_", with: "_nan_")) == nil)
        #expect(INSVCalibration(legacy.replacingOccurrences(of: "_2000_", with: "_1000_")) == nil)
    }

    @Test func scalesPolynomialByLegacyFocalLength() throws {
        let lens = [500, 500, 500, 0, 0, 90, 0, 0, 0, 1, -0.1, 0.2, -0.05, 2000, 1000, 112] as [Double]
        var back = lens
        back[1] = 1500
        back[8] = -0.07
        let tokens = [2.0] + lens + back + [132096]
        let calibration = try #require(INSVCalibration(tokens.map { String($0) }.joined(separator: "_")))
        #expect(calibration.version == 2)
        let first = calibration.lenses[0]
        // The leading term matches v1's equidistant focal length for the same radius.
        #expect(abs(first.radial.x * (96 * .pi / 180) - 0.5) < 1e-6)
        #expect(abs(first.radial.y / first.radial.x + 0.1) < 1e-6)
        #expect(first.distortion.w < 0)
        #expect(calibration.lenses[1].centre == SIMD2<Float>(0.5, 0.5))
        #expect(calibration.lenses[1].translation == SIMD3<Float>(0, 0, -0.07))
    }

    @Test func meiAnglesPointLensesAlongTheBodyAxis() {
        // A1 v3 angles: lens axes along body -z (front) and +z (rear), as with v1 and v2.
        let front = INSVLens.meiRotation(index: 0, yaw: -177.79, pitch: -89.981, roll: 89.366)
        let rear = INSVLens.meiRotation(index: 1, yaw: -1.585, pitch: 89.844, roll: -89.105)
        let axis = SIMD3<Float>(0, 0, 1)
        #expect(simd_dot(front.inverse.act(axis), SIMD3(0, 0, -1)) > cos(3 * .pi / 180))
        #expect(simd_dot(rear.inverse.act(axis), SIMD3(0, 0, 1)) > cos(3 * .pi / 180))
    }

    @Test func readsMeiDistortionAndTranslation() throws {
        let lens = [1, 400, 410, 500, 490, 0, 0, 0, 0.02, 0, 0, 0.1, -0.01, 0.02, 0.001, 0.002, 2000, 1000, 0] as [Double]
        var back = lens
        back[3] = 1500
        let tokens = [2.0] + lens + back + [197632]
        let calibration = try #require(INSVCalibration(tokens.map { String($0) }.joined(separator: "_")))
        let first = calibration.lenses[0]
        #expect(first.centre == SIMD2<Float>(0.5, 0.49))
        #expect(first.focal == SIMD2<Float>(0.4, 0.41))
        #expect(first.radial == SIMD4<Float>(0.1, -0.01, 0.02, 0))
        #expect(first.distortion == SIMD4<Float>(0, 0.001, 0.002, 1))
        #expect(first.translation == SIMD3<Float>(0.02, 0, 0))
    }

    @Test(arguments: [true, false])
    func readsIndexedAndContiguousTrailers(indexed: Bool) throws {
        let url = try writeTrailer(indexed: indexed)
        defer { try? FileManager.default.removeItem(at: url) }
        let metadata = try INSVMetadata.open(url)
        #expect(metadata.isA1)
        #expect(metadata.trailerStart == 16)
        #expect(metadata.trackOrder == 2)
        #expect(metadata.calibration?.version == 1)
        let gps = try #require(metadata.record(7))
        #expect(try gps.read(from: url, limit: 16) == Data([1, 2, 3]))
    }

    @Test func rejectsCorruptOffsetsAndProtobuf() throws {
        let url = try writeTrailer(indexed: true, badIndex: true)
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(throws: INSVError.self) { try INSVMetadata.open(url) }
        #expect(throws: INSVError.self) { try INSVProto(Data([0x12, 0xff])) }
        #expect(throws: INSVError.self) { try INSVProto(Data([0x00, 0x01])) }
        #expect(throws: INSVError.self) { try INSVProto(Data([0x08] + Array(repeating: 0xff, count: 10))) }
    }

    @Test func cameraMountingAndIMUAxesAreRightHanded() {
        let right = SIMD3<Float>(1, 0, 0), down = SIMD3<Float>(0, 1, 0), forward = SIMD3<Float>(0, 0, 1)
        let mounting = INSVMotion.a1Mounting
        #expect(simd_distance(mounting.act(down), -forward) < 1e-5)
        #expect(simd_distance(mounting.act(forward), -right) < 1e-5)
        #expect(simd_cross(INSVMotion.a1IMUToBody(right), INSVMotion.a1IMUToBody(down))
            == INSVMotion.a1IMUToBody(forward))
    }

    @Test func horizonAnchorRemovesHeadPitchAndEyeCant() {
        let yaw = simd_quatf(angle: .pi / 2, axis: SIMD3(0, 1, 0))
        let pitch = simd_quatf(angle: .pi / 4, axis: SIMD3(1, 0, 0))
        let left = yaw * pitch * simd_quatf(angle: 0.1, axis: SIMD3(0, 1, 0))
        let right = yaw * pitch * simd_quatf(angle: -0.1, axis: SIMD3(0, 1, 0))
        let anchor = VideoProjectionAnchor.horizonLevel(left: left, right: right)
        #expect(simd_distance(anchor.forward, SIMD3(-1, 0, 0)) < 1e-5)
        #expect(anchor.up == SIMD3(0, 1, 0))
        #expect(simd_distance(anchor.right, SIMD3(0, 0, -1)) < 1e-5)
    }

    @Test func samplesQuaternionAtMidExposure() {
        let turn = simd_quatf(angle: .pi / 2, axis: SIMD3(0, 1, 0))
        let motion = INSVMotion(poses: [
            .init(time: 0, attitude: INSVMotion.identity, follow: INSVMotion.identity),
            .init(time: 1, attitude: turn, follow: turn),
        ], exposures: [.init(time: 0.4, duration: 0.2)], useExposureClock: false,
           firstVideoTime: 0, frameInterval: 0.1, mounting: INSVMotion.identity)
        let forward = SIMD3<Float>(0, 0, 1)
        let middle = motion.interpolated(at: 0.5)
        let root = Float(0.5).squareRoot()
        #expect(simd_distance(middle.attitude.act(forward), SIMD3(root, 0, root)) < 1e-5)
        #expect(abs(motion.midExposure(0.4) - 0.5) < 1e-8)
        #expect(simd_distance(motion.rotation(at: 0.4, mode: .direction).act(forward), SIMD3(-root, 0, root)) < 1e-5)
        #expect(simd_distance(motion.rotation(at: 0.4, mode: .horizon).act(forward), forward) < 1e-5)
        #expect(simd_distance(motion.interpolated(at: 2).attitude.act(forward), turn.act(forward)) < 1e-5)
    }

    @Test func timestampsRawGyroEarlierByTheRecordedOffset() throws {
        let url = try writeTrailer(indexed: false, withMotion: true)
        defer { try? FileManager.default.removeItem(at: url) }
        let metadata = try INSVMetadata.open(url)
        let integrated = try INSVMotion.read(metadata, firstVideoTime: 0, frameInterval: 1.0 / 30, duration: 1)
        let motion = try #require(integrated)
        #expect(motion.poses.count == 2)
        #expect(abs(motion.poses[0].time - 0.0063) < 1e-8)
        #expect(abs(motion.poses[1].time - 0.0073) < 1e-8)
        #expect(simd_distance(motion.poses[0].attitude.act(SIMD3(0, 1, 0)), SIMD3(0, 1, 0)) < 1e-5)
    }

    @Test func projectsBothLensCentresAndFeathersTheirOverlap() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { return } // Headless jobs have no Metal device.
        let calibration = try #require(INSVCalibration(legacy))
        let queue = try #require(device.makeCommandQueue())
        let renderer = try INSVRenderer(device: device, pixelFormat: .bgra8Unorm_srgb)
        let cache = try textureCache(on: device)
        let pair = try INSVFramePair(front: lens(cache: cache) { _ in 40 },
                                     back: lens(cache: cache) { _ in 205 }, time: 0, skew: 0)
        let angles: [Float] = [-.pi, 0, .pi / 2]
        let target = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm_srgb,
                                                               width: 1, height: 1, mipmapped: false)
        target.usage = .renderTarget
        target.storageMode = .shared
        let command = try #require(queue.makeCommandBuffer())
        try renderer.prepare(pair, calibration: calibration, commandBuffer: command)
        let textures = try angles.map { angle in
            let texture = try #require(device.makeTexture(descriptor: target))
            let pass = MTLRenderPassDescriptor()
            pass.colorAttachments[0].texture = texture
            pass.colorAttachments[0].storeAction = .store
            let encoder = try #require(command.makeRenderCommandEncoder(descriptor: pass))
            let rotation = simd_float3x3(simd_quatf(angle: angle, axis: SIMD3(0, 1, 0)))
            renderer.encode(pair, calibration: calibration, viewToBody: rotation,
                            fov: SIMD4(-1, 1, -1, 1), encoder: encoder)
            encoder.endEncoding()
            return texture
        }
        command.commit()
        command.waitUntilCompleted()
        #expect(command.status == .completed)
        let levels = textures.map { texture in
            var pixel: UInt32 = 0
            texture.getBytes(&pixel, bytesPerRow: 4, from: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0)
            return Int(pixel & 255)
        }
        #expect(levels[0] < 75)
        #expect(levels[1] > 195)
        #expect(levels[2] > levels[0] + 20 && levels[2] < levels[1] - 20)
    }

    @Test func stereoDepthMovesEyesInOppositeDirectionsAndFallsBackToMono() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { return }
        let calibration = try #require(INSVCalibration(legacy.replacingOccurrences(of: "_90_", with: "_0_")))
        let queue = try #require(device.makeCommandQueue())
        let renderer = try INSVRenderer(device: device, pixelFormat: .bgra8Unorm_srgb, enableStereo: true)
        let cache = try textureCache(on: device)
        let gradient = try lens(cache: cache) { UInt8(10 + 7 * $0) }
        let pair = INSVFramePair(front: gradient, back: gradient, time: 3, skew: 0)
        let depthDescriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r16Float,
            width: 32, height: 32, mipmapped: false)
        depthDescriptor.usage = .shaderRead
        depthDescriptor.storageMode = .shared
        func depthTexture(flat: Bool) throws -> any MTLTexture {
            let texture = try #require(device.makeTexture(descriptor: depthDescriptor))
            let row = (0..<32).map { Float16(flat || $0 >= 8 ? 1 : 0) }
            let values = (0..<32).flatMap { _ in row }
            values.withUnsafeBytes {
                texture.replace(region: MTLRegionMake2D(0, 0, 32, 32), mipmapLevel: 0,
                                withBytes: $0.baseAddress!, bytesPerRow: 64)
            }
            return texture
        }
        let depth = try depthTexture(flat: false)
        let flat = try depthTexture(flat: true)
        let command = try #require(queue.makeCommandBuffer())
        try renderer.prepare(pair, calibration: calibration, commandBuffer: command)
        let range = try renderer.prepareStereoDepth(depth, commandBuffer: command)
        let flatRange = try renderer.prepareStereoDepth(flat, commandBuffer: command)
        let target = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm_srgb, width: 1, height: 1, mipmapped: false)
        target.usage = .renderTarget
        target.storageMode = .shared
        let eyes: [INSVStereoEye?] = [
            nil,
            .init(depth: depth, range: range, presentationTime: 3, shift: -0.02),
            .init(depth: depth, range: range, presentationTime: 3, shift: 0.02),
            .init(depth: depth, range: range, presentationTime: 2.97, shift: 0.02),
            .init(depth: flat, range: flatRange, presentationTime: 3, shift: 0.02),
            .init(depth: depth, range: range, presentationTime: 3, shift: 0),
        ]
        let textures = try eyes.map { eye in
            let output = try #require(device.makeTexture(descriptor: target))
            let pass = MTLRenderPassDescriptor()
            pass.colorAttachments[0].texture = output
            pass.colorAttachments[0].storeAction = .store
            let encoder = try #require(command.makeRenderCommandEncoder(descriptor: pass))
            renderer.encode(pair, calibration: calibration,
                            viewToBody: simd_float3x3(diagonal: SIMD3(1, -1, -1)),
                            fov: SIMD4(-1, 1, -1, 1), stereo: eye, encoder: encoder)
            encoder.endEncoding()
            return output
        }
        command.commit()
        command.waitUntilCompleted()
        #expect(command.status == .completed)
        let levels = textures.map { texture in
            var pixel: UInt32 = 0
            texture.getBytes(&pixel, bytesPerRow: 4, from: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0)
            return Int(pixel & 255)
        }
        #expect(levels[1] < levels[0] && levels[0] < levels[2])
        #expect(levels[3] == levels[0])
        #expect(levels[4] == levels[0])
        #expect(levels[5] == levels[0])
    }

    private func textureCache(on device: any MTLDevice) throws -> CVMetalTextureCache {
        var cache: CVMetalTextureCache?
        #expect(CVMetalTextureCacheCreate(nil, nil, device, nil, &cache) == kCVReturnSuccess)
        return try #require(cache)
    }

    private func lens(cache: CVMetalTextureCache, luma: (Int) -> UInt8) throws -> INSVTexture {
        var buffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(nil, 32, 32, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
            [kCVPixelBufferIOSurfacePropertiesKey as String: [:],
             kCVPixelBufferMetalCompatibilityKey as String: true] as CFDictionary, &buffer)
        #expect(status == kCVReturnSuccess)
        let image = try #require(buffer)
        CVPixelBufferLockBaseAddress(image, [])
        defer { CVPixelBufferUnlockBaseAddress(image, []) }
        let y = try #require(CVPixelBufferGetBaseAddressOfPlane(image, 0)).assumingMemoryBound(to: UInt8.self)
        let uv = try #require(CVPixelBufferGetBaseAddressOfPlane(image, 1))
        let stride = CVPixelBufferGetBytesPerRowOfPlane(image, 0)
        for row in 0..<32 {
            for x in 0..<32 { y[row * stride + x] = luma(x) }
        }
        memset(uv, 128, CVPixelBufferGetBytesPerRowOfPlane(image, 1) * CVPixelBufferGetHeightOfPlane(image, 1))
        var format: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: image, formatDescriptionOut: &format)
        return try INSVTexture(buffer: image, format: #require(format), cache: cache)
    }

    @Test func repairsA1BlankHEVCHeaderFromSPS() throws {
        var config = Data(repeating: 0, count: 23)
        config[0] = 1
        config[22] = 1
        config.append(contentsOf: [33, 0, 1, 0, 15])
        let profile: [UInt8] = [1, 96, 24, 12, 7, 1, 2, 4, 8, 16, 32, 183]
        config.append(contentsOf: [0x42, 1, 1] + profile)
        let repaired = try #require(INSVHEVC.repairConfiguration(config))
        #expect(Array(repaired[1..<13]) == profile)
        #expect(INSVHEVC.repairConfiguration(repaired) == nil)
        #expect(INSVHEVC.repairConfiguration(Data(config.dropLast())) == nil)
    }

    private func writeTrailer(indexed: Bool, badIndex: Bool = false, withMotion: Bool = false) throws -> URL {
        var info = Data([0x12, 14])
        info.append(contentsOf: "Antigravity A1".utf8)
        info.append(contentsOf: [0x2a, UInt8(legacy.utf8.count)])
        info.append(contentsOf: legacy.utf8)
        info.append(contentsOf: [0x80, 0x05, 0x02]) // protobuf field 80, value 2
        if withMotion {
            info.append(contentsOf: [0xc0, 0x01, 0x00]) // Capture origin is zero.
            info.append(contentsOf: [0xe1, 0x01]) // Fixed64 gyro offset in milliseconds.
            var offset = 3.7.bitPattern.littleEndian
            withUnsafeBytes(of: &offset) { info.append(contentsOf: $0) }
            info.append(contentsOf: [0xe8, 0x01, 1, 0xf0, 0x03, 1]) // Has offset and raw gyro.
            info.append(contentsOf: [0x8a, 0x04, 5, 8, 32, 16, 0xd0, 0x0f]) // 32 g and 2000 dps.
        }
        var payload = Data()
        if indexed {
            payload.append(info)
            payload.append(contentsOf: [1, 2, 3])
            payload.append(contentsOf: [1, 1])
            append32(UInt32(info.count), to: &payload)
            append32(badIndex ? UInt32.max : 0, to: &payload)
            payload.append(contentsOf: [7, 0])
            append32(3, to: &payload)
            append32(UInt32(info.count), to: &payload)
            payload.append(contentsOf: [0, 0])
            append32(20, to: &payload)
        } else {
            payload.append(info)
            payload.append(contentsOf: [1, 1])
            append32(UInt32(info.count), to: &payload)
            payload.append(contentsOf: [1, 2, 3, 0, 7])
            append32(3, to: &payload)
            if withMotion {
                for stamp in [UInt64(10_000), UInt64(11_000)] {
                    var sampleTime = stamp.littleEndian
                    withUnsafeBytes(of: &sampleTime) { payload.append(contentsOf: $0) }
                    for axis in [32768, 33792, 32768, 32768, 32768, 32768] {
                        var value = UInt16(axis).littleEndian
                        withUnsafeBytes(of: &value) { payload.append(contentsOf: $0) }
                    }
                }
                payload.append(contentsOf: [0, 3])
                append32(40, to: &payload)
            }
        }
        payload.append(Data(repeating: 0, count: 32))
        append32(UInt32(payload.count + 40), to: &payload)
        append32(3, to: &payload)
        payload.append(contentsOf: "8db42d694ccc418790edff439fe026bf".utf8)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".insv")
        try (Data(repeating: 0, count: 16) + payload).write(to: url)
        return url
    }

    private func append32(_ value: UInt32, to bytes: inout Data) {
        withUnsafeBytes(of: value.littleEndian) { bytes.append(contentsOf: $0) }
    }
}
