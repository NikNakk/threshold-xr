@preconcurrency import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import Metal
import simd
import UniformTypeIdentifiers

@MainActor
enum INSVCommand {
    static func run(_ args: [String]) async throws {
        guard args.count >= 2 else {
            throw INSVError.invalid("Usage: --inspect-insv FILE or --preview-insv FILE PNG [seconds] [panorama|viewport|seam|off] or --benchmark-insv FILE [seconds] or --stereo-preview-insv FILE MODEL PNG [seconds] [disparity] or --generate-spherical-depth-insv FILE MODEL DIRECTORY [start-seconds] [frames|all] [stride]")
        }
        let url = URL(fileURLWithPath: args[1])
        if args[0] == "--inspect-insv" {
            let (metadata, asset, tracks) = try await INSVPlayback.inspect(url)
            print(metadata.report)
            for box in try metadata.containerReport() { print(box) }
            for (index, track) in tracks.enumerated() {
                let atoms = CMFormatDescriptionGetExtension(track.format, extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms)
                    as? [String: Data]
                let profile = atoms?["hvcC"].flatMap { $0.count >= 23 ? Int($0[1] & 31) : nil }
                let full = CMFormatDescriptionGetExtension(track.format, extensionKey: kCMFormatDescriptionExtension_FullRangeVideo)
                    as? Bool ?? false
                print(String(format: "Video %d ID=%d %@ %dx%d %.3f fps at %.4f s for %.4f s HEVC profile=%@ range=%@",
                    index, track.track.trackID, fourCC(track.codec), track.size.width, track.size.height, track.fps,
                    track.range.start.seconds, track.range.duration.seconds, profile.map(String.init) ?? "unknown", full ? "full" : "video"))
            }
            let other = try await asset.load(.tracks).filter { $0.mediaType != .video }
            print("Other tracks: \(other.map { $0.mediaType.rawValue }.joined(separator: ", "))")
            return
        }
        guard let device = MTLCreateSystemDefaultDevice() else { throw INSVError.invalid("Metal is unavailable") }
        let source = try await INSVPlayback.open(url, device: device)
        try await source.prepare()
        if args[0] == "--depth-reprojection-insv" {
            #if canImport(DepthReprojectionCore)
            try await INSVReprojectionPreview.run(args, source: source, device: device)
            return
            #else
            throw INSVError.invalid("Build Threshold Home with THRESHOLD_DEPTH_CORE_PATH to use shared reprojection")
            #endif
        }
        if args[0] == "--benchmark-insv" {
            let seconds = args.count > 2 ? Double(args[2]) : source.duration.seconds
            guard let seconds, seconds > 0, seconds.isFinite else { throw INSVError.invalid("Invalid benchmark duration") }
            try await benchmark(source, seconds: seconds)
            return
        }
        if args[0] == "--generate-spherical-depth-insv" {
            guard (4...7).contains(args.count) else {
                throw INSVError.invalid("Usage: --generate-spherical-depth-insv FILE MODEL DIRECTORY [start-seconds] [frames|all] [stride]")
            }
            let start = args.count > 4 ? Double(args[4]) : 0
            let count = args.count > 5 ? Int(args[5]) : 1
            let allFrames = args.count > 5 && args[5] == "all"
            let stride = args.count > 6 ? Int(args[6]) : 1
            guard let start, start.isFinite, (0...source.duration.seconds).contains(start),
                  allFrames || (count.map { $0 > 0 } ?? false), let stride, (1...10_000).contains(stride) else {
                throw INSVError.invalid("Specify a time within the clip, a positive frame count or 'all', and a stride between 1 and 10000")
            }
            try await INSVDepthSidecar.generate(source: source, modelURL: URL(fileURLWithPath: args[2]),
                destination: URL(fileURLWithPath: args[3], isDirectory: true),
                start: start, count: allFrames ? nil : count, stride: stride, device: device)
            return
        }
        if args[0] == "--stereo-preview-insv" {
            guard (4...6).contains(args.count) else {
                throw INSVError.invalid("Usage: --stereo-preview-insv FILE MODEL PNG [seconds] [disparity]")
            }
            let time = args.count > 4 ? Double(args[4]) : 0
            let disparity = args.count > 5 ? Float(args[5]) : 0.02
            guard let time, time.isFinite, (0...source.duration.seconds).contains(time),
                  let disparity, (0...0.04).contains(disparity) else {
                throw INSVError.invalid("Preview time must be inside the recording and disparity must be between 0 and 0.04")
            }
            if time > 0 { source.seek(to: time) }
            let frame = try await waitForFrame(source)
            try await INSVStereoPreview.render(source: source, pair: frame, modelURL: URL(fileURLWithPath: args[2]),
                                                output: URL(fileURLWithPath: args[3]), disparity: disparity, device: device)
            return
        }
        guard args.count >= 3 else { throw INSVError.invalid("Supply a destination PNG path") }
        let time = args.count > 3 ? Double(args[3]) : 0
        guard let time, time.isFinite, time >= 0, time <= source.duration.seconds else {
            throw INSVError.invalid("Preview time is outside the recording")
        }
        let previewMode = args.count > 4 ? args[4] : "panorama"
        guard ["panorama", "viewport", "seam", "off"].contains(previewMode) else {
            throw INSVError.invalid("Unknown preview mode \(previewMode)")
        }
        if previewMode == "off" { source.stabilization = .off }
        if time > 0 { source.seek(to: time) }
        let frame = try await waitForFrame(source)
        try preview(source: source, frame: frame, device: device, panorama: previewMode != "viewport",
                    showSeams: previewMode == "seam", destination: URL(fileURLWithPath: args[2]))
        print(String(format: "Rendered PTS %.6f s, lens skew %.3f ms, motion %@",
                     frame.time, frame.skew * 1000, source.motion == nil ? "unavailable" : "available"))
        print(source.decoder.diagnostics)
    }

    private static func fourCC(_ code: FourCharCode) -> String {
        String(bytes: (0..<4).reversed().map { UInt8(truncatingIfNeeded: code >> ($0 * 8)) }, encoding: .ascii) ?? "?"
    }

    private static func waitForFrame(_ source: INSVPlayback) async throws -> INSVFramePair {
        let deadline = ProcessInfo.processInfo.systemUptime + 15
        while ProcessInfo.processInfo.systemUptime < deadline {
            if let error = source.decoder.failure { throw INSVError.invalid(error) }
            if let frame = source.latestFrame() { return frame }
            try await Task.sleep(for: .milliseconds(5))
        }
        throw INSVError.invalid("Timed out waiting for requested preview frame")
    }

    private static func benchmark(_ source: INSVPlayback, seconds: Double) async throws {
        let started = ProcessInfo.processInfo.systemUptime
        var first: Double?
        var last = -Double.infinity
        var presented = 0
        let limit = min(seconds, source.duration.seconds)
        source.play()
        while source.time < limit - 0.001 {
            let frame = try await waitForFrame(source)
            if frame.time > last {
                first = first ?? frame.time
                last = frame.time
                presented += 1
            }
            guard ProcessInfo.processInfo.systemUptime - started <= limit + 20 else {
                throw INSVError.invalid("Playback clock did not reach the requested benchmark duration")
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        source.pause()
        let expected = Int(((last - (first ?? last)) / source.frameInterval).rounded()) + 1
        print(String(format: "Playback %.3f s in %.3f s, %d distinct pairs, %d skipped within presented span",
                     source.time, ProcessInfo.processInfo.systemUptime - started, presented, max(0, expected - presented)))
        print(source.decoder.diagnostics)
    }

    private static func preview(source: INSVPlayback, frame: INSVFramePair, device: any MTLDevice, panorama: Bool,
                                showSeams: Bool, destination: URL) throws {
        let width = panorama ? 1920 : 1280
        let height = panorama ? 960 : 720
        let format = MTLPixelFormat.bgra8Unorm_srgb
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width,
                                                                  height: height, mipmapped: false)
        descriptor.usage = .renderTarget
        descriptor.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: descriptor),
              let command = device.makeCommandQueue()?.makeCommandBuffer() else {
            throw INSVError.invalid("Could not allocate Metal preview target")
        }
        let renderer = try INSVRenderer(device: device, pixelFormat: format)
        try renderer.prepare(frame, calibration: source.calibration, commandBuffer: command)
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = texture
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store
        guard let encoder = command.makeRenderCommandEncoder(descriptor: pass) else {
            throw VideoRendererError.renderEncoderCreationFailed
        }
        let rotation = simd_float3x3(source.bodyRotation(for: frame.time))
        let xrToUpright = simd_float3x3(diagonal: SIMD3(1, -1, -1))
        renderer.encode(frame, calibration: source.calibration, viewToBody: rotation * xrToUpright,
                        fov: SIMD4(-1, 1, -0.5625, 0.5625), showSeams: showSeams, panorama: panorama, encoder: encoder)
        encoder.endEncoding()
        command.commit()
        command.waitUntilCompleted()
        if let error = command.error { throw error }

        try writePNG(texture, destination: destination)
        print(String(format: "Metal GPU %.3f ms (\(width)×\(height))", (command.gpuEndTime - command.gpuStartTime) * 1000))
    }

    static func writePNG(_ texture: any MTLTexture, destination: URL) throws {
        let width = texture.width
        let height = texture.height
        // PNG export is the only CPU readback. Playback and GPU consumers render to textures.
        var bytes = Data(count: width * height * 4)
        bytes.withUnsafeMutableBytes { data in
            texture.getBytes(data.baseAddress!, bytesPerRow: width * 4,
                from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
        }
        guard let provider = CGDataProvider(data: bytes as CFData),
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                  bytesPerRow: width * 4, space: colorSpace,
                  bitmapInfo: [.byteOrder32Little, CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue)],
                  provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent),
              let output = CGImageDestinationCreateWithURL(destination as CFURL, UTType.png.identifier as CFString, 1, nil)
        else { throw INSVError.invalid("Could not create PNG preview") }
        CGImageDestinationAddImage(output, image, nil)
        guard CGImageDestinationFinalize(output) else { throw INSVError.invalid("Could not write PNG preview") }
    }
}
