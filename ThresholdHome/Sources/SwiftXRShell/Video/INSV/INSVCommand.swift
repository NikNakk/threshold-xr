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
        if args[0] == "--depth-queue-insv" {
            // Drives the depth library from the command line: --depth-queue-insv FILE [FILE...] queues the
            // files; then any of --first-after / --pause-after / --resume-after / --delete-after SECONDS FILE
            // ask for a clip first (as Generate depth does while it plays), pause it, resume it or delete its
            // track at that time. Prints each state change until nothing is left to do, then the track list.
            var files = Array(args.dropFirst())
            var actions: [(seconds: Double, verb: String, path: String)] = []
            while let k = files.firstIndex(where: { $0.hasPrefix("--") && $0.hasSuffix("-after") }), k + 2 < files.count,
                  let seconds = Double(files[k + 1]) {
                actions.append((seconds, String(files[k].dropFirst(2).dropLast(6)), files[k + 2]))
                files.removeSubrange(k...(k + 2))
            }
            actions.sort { $0.seconds < $1.seconds }
            let library = INSVDepthLibrary.shared
            guard library.isAvailable else { throw INSVError.invalid("Set THRESHOLD_DA360_MODEL to the DA360 model package") }
            for file in files { library.enqueue(file) }
            let started = ProcessInfo.processInfo.systemUptime
            var shown: [String: String] = [:]
            while true {
                let elapsed = ProcessInfo.processInfo.systemUptime - started
                while let next = actions.first, elapsed >= next.seconds {
                    actions.removeFirst()
                    print(String(format: "%6.1f s  -- %@ %@", elapsed, next.verb, URL(fileURLWithPath: next.path).lastPathComponent))
                    switch next.verb {
                    case "first", "resume": library.enqueue(next.path, first: next.verb == "first")
                    case "pause": library.pause(next.path)
                    case "delete": await library.delete(clip: next.path)
                    default: throw INSVError.invalid("Unknown action --\(next.verb)-after")
                    }
                }
                for (path, state) in library.states {
                    let coarse = if case let .generating(f, _) = state { "generating \(Int(f * 10) * 10)%" } else { "\(state)" }
                    if shown[path] != coarse {
                        shown[path] = coarse
                        print(String(format: "%6.1f s  %@: %@", elapsed, URL(fileURLWithPath: path).lastPathComponent, coarse))
                    }
                }
                if actions.isEmpty, library.isIdle { break }
                try await Task.sleep(for: .milliseconds(250))
            }
            library.reloadTracks()
            for track in library.tracks {
                print("Track \(track.name): \(track.bytes.depthSizeLabel), complete \(track.complete), "
                      + "fraction \(track.fraction.map { String(format: "%.3f", $0) } ?? "unknown")")
            }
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
        if args[0] == "--scale-track-insv" {
            // Fit a DA360 sidecar's metric scale to the recording's GPS; rewrites the sidecar's manifest.
            #if canImport(DepthReprojectionCore)
            guard (3...4).contains(args.count), let stride = args.count > 3 ? Int(args[3]) : 5, (1...1000).contains(stride) else {
                throw INSVError.invalid("Usage: --scale-track-insv FILE SIDECAR [sample-stride]")
            }
            try await INSVScaleTrack.run(source: source, sidecar: URL(fileURLWithPath: args[2], isDirectory: true),
                                         stride: stride, device: device)
            return
            #else
            throw INSVError.invalid("Build Threshold Home with THRESHOLD_DEPTH_CORE_PATH to fit scale tracks")
            #endif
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
        if args[0] == "--export-da360-insv" {
            // Camera-fixed blended panoramas for offline panoramic depth, in the sidecar's
            // atlas orientation: records of PTS (Float64) then BGRA rows, for every frame.
            // Optional FIRST-FRAME and COUNT export part of the clip, e.g. a high-resolution colour guide.
            guard args.count == 5 || args.count == 7, let width = Int(args[3]), let height = Int(args[4]), width == 2 * height, height > 0 else {
                throw INSVError.invalid("Usage: --export-da360-insv FILE RAW WIDTH HEIGHT [FIRST-FRAME COUNT]")
            }
            let atlas = simd_float3x3(INSVMotion.a1Mounting) * simd_float3x3(diagonal: SIMD3(1, -1, -1))
            let all = Int((source.duration.seconds / source.frameInterval).rounded(.up))
            let first = args.count == 7 ? Int(args[5]) : 0, count = args.count == 7 ? Int(args[6]) : all
            guard let first, let count, first >= 0, count > 0, first < all else {
                throw INSVError.invalid("Specify a first frame inside the clip and a positive count")
            }
            let frames = min(count, all - first)
            try await exportPanoramas(source, device: device, to: URL(fileURLWithPath: args[2]), start: first, count: frames,
                                      width: width, height: height, layers: 1, rotation: { _ in atlas }, stopAtEnd: true)
            return
        }
        if args[0] == "--preview-insv", args.count == 6, args[4] == "lens-pairs" {
            guard let start = Int(args[3]), let count = Int(args[5]), start >= 0, count > 0 else {
                throw INSVError.invalid("Usage: --preview-insv FILE RAW FIRST-FRAME lens-pairs COUNT")
            }
            try await exportLensPairs(source, device: device, to: URL(fileURLWithPath: args[2]), start: start, count: count)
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

    private static func exportLensPairs(_ source: INSVPlayback, device: any MTLDevice, to file: URL, start: Int, count: Int) async throws {
        let basis = simd_float3x3(diagonal: SIMD3<Float>(1, -1, -1))
        try await exportPanoramas(source, device: device, to: file, start: start, count: count, width: 1920, height: 960,
                                  layers: 3, rotation: { simd_float3x3(source.bodyRotation(for: $0)) * basis }, stopAtEnd: false)
    }

    private static func exportPanoramas(_ source: INSVPlayback, device: any MTLDevice, to file: URL, start: Int, count: Int,
                                        width: Int, height: Int, layers: Int,
                                        rotation viewToBody: (Double) -> simd_float3x3, stopAtEnd: Bool) async throws {
        let format = MTLPixelFormat.bgra8Unorm_srgb
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width, height: height, mipmapped: false)
        descriptor.usage = .renderTarget
        descriptor.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: descriptor), let queue = device.makeCommandQueue(),
              FileManager.default.createFile(atPath: file.path, contents: nil) else {
            throw INSVError.invalid("Could not create lens-pair export target")
        }
        let out = try FileHandle(forWritingTo: file)
        defer { try? out.close() }
        let renderer = try INSVRenderer(device: device, pixelFormat: format)
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = texture
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store
        var bytes = Data(count: 8 + layers * width * height * 4)
        let interval = source.frameInterval
        _ = source.decoder.request(time: Double(start) * interval, seeking: true)
        var previous = -Double.infinity
        for frame in start..<(start + count) {
            let time = Double(frame) * interval
            let deadline = ProcessInfo.processInfo.systemUptime + 15
            var matched: INSVFramePair?
            while ProcessInfo.processInfo.systemUptime < deadline {
                if let error = source.decoder.failure { throw INSVError.invalid(error) }
                if let pair = source.decoder.request(time: time), pair.time > previous, abs(pair.time - time) < 0.45 * interval {
                    matched = pair
                    break
                }
                try await Task.sleep(for: .milliseconds(3))
            }
            guard let pair = matched else {
                if stopAtEnd, time > source.duration.seconds - 2 * interval { break }
                throw INSVError.invalid("Could not decode exact lens pair near \(time) s")
            }
            guard abs(pair.skew) < 0.001 else { throw INSVError.invalid("Lens pair is out of sync") }
            let rotation = viewToBody(pair.time)
            bytes.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) in
                raw.storeBytes(of: pair.time.bitPattern.littleEndian, as: UInt64.self)
            }
            if layers == 3 {
                let q = source.bodyRotation(for: pair.time)
                print("Frame \(frame) body rotation \(q.imag.x) \(q.imag.y) \(q.imag.z) \(q.real)")
            }
            for lens in 0..<layers {
                guard let cmd = queue.makeCommandBuffer() else {
                    throw INSVError.invalid("Could not create lens-pair command buffer")
                }
                if lens == 0 { try renderer.prepare(pair, calibration: source.calibration, commandBuffer: cmd) }
                guard let encoder = cmd.makeRenderCommandEncoder(descriptor: pass) else {
                    throw VideoRendererError.renderEncoderCreationFailed
                }
                renderer.encode(pair, calibration: source.calibration, viewToBody: rotation,
                                fov: .zero, panorama: true, previewLens: UInt32(lens), encoder: encoder)
                encoder.endEncoding()
                try await INSVDepthInference.complete(cmd)
                bytes.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) in
                    texture.getBytes(raw.baseAddress! + 8 + lens * width * height * 4, bytesPerRow: width * 4,
                                     from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
                }
            }
            try out.write(contentsOf: bytes)
            previous = pair.time
            if layers == 3 || frame % 100 == 0 {
                print(String(format: "Frame %d at %.6f s, lens skew %.3f ms", frame, pair.time, pair.skew * 1000))
            }
        }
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
