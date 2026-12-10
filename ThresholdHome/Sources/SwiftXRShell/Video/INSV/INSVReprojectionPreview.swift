#if canImport(DepthReprojectionCore)
import DepthReprojectionCore
import Foundation
import Metal
import simd

@MainActor
enum INSVReprojectionPreview {
    static func run(_ args: [String], source: INSVPlayback, device: MTLDevice) async throws {
        guard (7...9).contains(args.count), let time = Double(args[4]), time.isFinite,
              (0..<source.duration.seconds).contains(time),
              let scale = Float(args[5]), scale.isFinite, scale > 0,
              let offset = Float(args[6]), offset.isFinite,
              let baseline = args.count > 7 ? Float(args[7]) : 0.064, baseline.isFinite, baseline >= 0,
              let yaw = args.count > 8 ? Float(args[8]) : 0, yaw.isFinite else {
            throw INSVError.invalid("Usage: --depth-reprojection-insv FILE SIDECAR PNG SECONDS INVERSE_SCALE INVERSE_OFFSET [BASELINE_METRES] [YAW_DEGREES]")
        }
        guard let motion = source.motion else { throw INSVError.invalid("Physical orientation is unavailable") }
        let sidecar = try INSVDepthReader(directory: URL(fileURLWithPath: args[2], isDirectory: true))
        try await sidecar.verifyRecording(source.metadata.url)
        let tolerance = source.frameInterval * 0.45
        guard let depth = sidecar.nearestFrame(to: time, tolerance: source.frameInterval) else {
            throw INSVError.invalid("No spherical depth frame at the requested time")
        }
        let pair = try await decode(source, at: depth.ptsSeconds, tolerance: tolerance)
        let depths = try await sidecar.read(depth).textures(on: device)
        // THRESHOLD_PREVIEW_EYE=WxH times each eye at a headset's own size (default 1024×1024).
        let eye = ProcessInfo.processInfo.environment["THRESHOLD_PREVIEW_EYE"]?.split(separator: "x").compactMap { Int($0) }
        let width = eye?.count == 2 ? eye![0] : 1024, height = eye?.count == 2 ? eye![1] : 1024
        let renderer = try INSVRenderer(device: device, pixelFormat: .bgra8Unorm_srgb)
        let reprojection = try INSVReprojection(device: device, destinationFormat: .bgra8Unorm_srgb,
                                                motion: motion, atlasToBody: sidecar.atlasToBody, scale: scale, offset: offset,
                                                tearThreshold: sidecar.manifest.tearThreshold)
        let output = try texture(device, width: width * 2, height: height * 3)
        guard let queue = device.makeCommandQueue(), let ingest = queue.makeCommandBuffer() else {
            throw INSVError.invalid("Could not create the preview command queue")
        }
        let yawRotation = simd_quatf(angle: yaw * .pi / 180, axis: SIMD3(0, 1, 0))
        let orientation = simd_normalize(reprojection.physicalOrientation(at: pair.time) * yawRotation)
        let tangents = SIMD4<Float>(-1, 1, -1, 1)
        let prepared = try reprojection.prepare(pair, calibration: source.calibration, depth: depths.depth,
                                                confidence: depths.confidence, inverseDepthScale: depth.inverseDepthScale ?? 1,
                                                stitchColor: true, command: ingest)
        try await INSVDepthInference.complete(ingest)
        var prepareTimes: [Bool: [Double]] = [true: [], false: []]
        var lensPrepared = prepared
        for run in 0..<60 {
            for stitch in [true, false] {
                guard let command = queue.makeCommandBuffer() else { throw INSVError.invalid("Could not time preparation") }
                let p = try reprojection.prepare(pair, calibration: source.calibration, depth: depths.depth,
                                                 confidence: depths.confidence, inverseDepthScale: depth.inverseDepthScale ?? 1,
                                                 stitchColor: stitch, command: command)
                try await INSVDepthInference.complete(command)
                if run >= 10 { prepareTimes[stitch]!.append(gpuMS(command)) }
                if !stitch { lensPrepared = p }
            }
        }
        let stitched = prepareTimes[true]!.sorted(), placeholder = prepareTimes[false]!.sorted()
        print(String(format: "Per new video frame, GPU median/p95: atlas stitch + ingest %.2f/%.2f ms, ingest alone %.2f/%.2f ms",
                     stitched[25], stitched[47], placeholder[25], placeholder[47]))
        let viewToBody = simd_float3x3(sidecar.atlasToBody * prepared.observation.pose.orientation.inverse * orientation)
        // All comparison rows use the same pose and FOV: direct video on top, then depth with colour
        // from the stitched atlas, then depth with colour from the lenses along the warped rays.
        // Both depth rows retain direct video wherever the depth warp has no valid coverage.
        func direct(_ encoder: MTLRenderCommandEncoder) {
            renderer.encode(pair, calibration: source.calibration, viewToBody: viewToBody,
                            fov: tangents, encoder: encoder)
        }
        let projection = ProjectionModel.perspective(tanLeft: -1, tanRight: 1, tanDown: -1, tanUp: 1)
        func drawRow(depthAware: Bool, fullResolution: Bool = false, command: MTLCommandBuffer) throws {
            try renderer.prepare(pair, calibration: source.calibration, commandBuffer: command)
            for eye in 0..<2 {
                var warped: MTLTexture?
                if depthAware {
                    let position = orientation.act(SIMD3((Float(eye) - 0.5) * baseline, 0, 0))
                    let target = TargetView(pose: Pose(orientation: orientation, position: position),
                                            projection: projection, width: width, height: height)
                    warped = try reprojection.warp(fullResolution ? lensPrepared : prepared, target: target,
                                                   rayOffsets: fullResolution, command: command)
                }
                let load: MTLLoadAction = depthAware || eye != 0 ? .load : .clear
                let encoder = try renderEncoder(output, load: load, command: command)
                encoder.setViewport(viewport(x: eye * width, y: depthAware ? (fullResolution ? 2 : 1) * height : 0, width: width, height: height))
                if fullResolution, let warped {
                    renderer.encode(pair, calibration: source.calibration, viewToBody: viewToBody, fov: tangents,
                                    rayOffsets: (warped, simd_float3x3(sidecar.atlasToBody)), encoder: encoder)
                } else {
                    direct(encoder)
                    if let warped { reprojection.present(warped, encoder: encoder) }
                }
                encoder.endEncoding()
            }
        }
        let frames = 100, warmup = 20
        var directTimes: [Double] = []
        var depthTimes: [Double] = []
        var fullTimes: [Double] = []
        for index in 0..<(frames + warmup) {
            guard let rotation = queue.makeCommandBuffer(), let stereo = queue.makeCommandBuffer(),
                  let full = queue.makeCommandBuffer() else {
                throw INSVError.invalid("Could not encode the INSV comparison")
            }
            // THRESHOLD_PREVIEW_PACE_MS spaces the runs like a headset's frames instead of back to back.
            if let pace = ProcessInfo.processInfo.environment["THRESHOLD_PREVIEW_PACE_MS"].flatMap(Double.init) {
                try await Task.sleep(for: .milliseconds(pace))
            }
            try drawRow(depthAware: false, command: rotation)
            try await INSVDepthInference.complete(rotation)
            if let pace = ProcessInfo.processInfo.environment["THRESHOLD_PREVIEW_PACE_MS"].flatMap(Double.init) {
                try await Task.sleep(for: .milliseconds(pace))
            }
            try drawRow(depthAware: true, command: stereo)
            try await INSVDepthInference.complete(stereo)
            if let pace = ProcessInfo.processInfo.environment["THRESHOLD_PREVIEW_PACE_MS"].flatMap(Double.init) {
                try await Task.sleep(for: .milliseconds(pace))
            }
            try drawRow(depthAware: true, fullResolution: true, command: full)
            try await INSVDepthInference.complete(full)
            if index >= warmup {
                fullTimes.append(gpuMS(full))
                directTimes.append(gpuMS(rotation))
                depthTimes.append(gpuMS(stereo))
            }
        }
        directTimes.sort()
        depthTimes.sort()
        fullTimes.sort()
        withExtendedLifetime(pair) {}
        try INSVCommand.writePNG(output, destination: URL(fileURLWithPath: args[3]))
        print(String(format: "INSV PTS %.6f s, depth PTS %.6f s, baseline %.3f m, stitch + ingest %.2f ms (one sample)", pair.time, depth.ptsSeconds, baseline, gpuMS(ingest)))
        let p95 = Int(ceil(0.95 * Double(frames))) - 1
        print(String(format: "Both eyes at %d×%d each, GPU median/p95 of %d runs: direct %.2f/%.2f ms, depth + direct fallback %.2f/%.2f ms, depth with lens colour %.2f/%.2f ms",
                     width, height, frames, directTimes[frames / 2], directTimes[p95], depthTimes[frames / 2], depthTimes[p95],
                     fullTimes[frames / 2], fullTimes[p95]))
    }

    private static func decode(_ source: INSVPlayback, at pts: Double, tolerance: Double) async throws -> INSVFramePair {
        source.seek(to: pts)
        let deadline = ProcessInfo.processInfo.systemUptime + 15
        while ProcessInfo.processInfo.systemUptime < deadline {
            if let error = source.decoder.failure { throw INSVError.invalid(error) }
            if let pair = source.latestFrame(), abs(pair.time - pts) <= tolerance { return pair }
            try await Task.sleep(for: .milliseconds(5))
        }
        throw INSVError.invalid("Could not match a decoded INSV pair to the sidecar timestamp")
    }

    private static func texture(_ device: MTLDevice, width: Int, height: Int) throws -> MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm_srgb,
            width: width, height: height, mipmapped: false)
        descriptor.storageMode = .shared
        descriptor.usage = .renderTarget
        guard let texture = device.makeTexture(descriptor: descriptor) else {
            throw INSVError.invalid("Could not allocate a preview colour texture")
        }
        return texture
    }

    private static func renderEncoder(_ target: MTLTexture, load: MTLLoadAction, command: MTLCommandBuffer) throws -> MTLRenderCommandEncoder {
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = load
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        guard let encoder = command.makeRenderCommandEncoder(descriptor: pass) else {
            throw INSVError.invalid("Could not create the reprojection comparison encoder")
        }
        return encoder
    }

    private static func viewport(x: Int, y: Int, width: Int, height: Int) -> MTLViewport {
        MTLViewport(originX: Double(x), originY: Double(y), width: Double(width), height: Double(height), znear: 0, zfar: 1)
    }

    private static func gpuMS(_ command: MTLCommandBuffer) -> Double {
        1000 * (command.gpuEndTime - command.gpuStartTime)
    }

}
#endif
