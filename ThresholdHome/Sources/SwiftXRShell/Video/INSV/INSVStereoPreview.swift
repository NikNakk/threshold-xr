import Metal
import simd

/// Desktop experiment for image-to-image Core ML models that output relative inverse depth.
@MainActor
enum INSVStereoPreview {
    static func render(source: INSVPlayback, pair: INSVFramePair, modelURL: URL, output: URL,
                       disparity: Float, device: any MTLDevice) async throws {
        let inference = try await INSVDepthInference(modelURL: modelURL, device: device)
        let width = inference.width
        let height = inference.height
        let renderer = try INSVRenderer(device: device, pixelFormat: .bgra8Unorm, enableStereo: true)
        let body = simd_float3x3(source.bodyRotation(for: pair.time)) * simd_float3x3(diagonal: SIMD3(1, -1, -1))
        let horizontal = tan(Float.pi * 40 / 180)
        let vertical = horizontal * Float(height) / Float(width)
        let fov = SIMD4(-horizontal, horizontal, -vertical, vertical)

        let depth = try await inference.predict(pair: pair, calibration: source.calibration,
                                                renderer: renderer, viewToBody: body, fov: fov)

        let eyeWidth = 1024
        let eyeHeight = max(1, Int((Double(eyeWidth) * Double(height) / Double(width)).rounded()))
        guard eyeHeight <= 4096 else { throw INSVError.invalid("The model's aspect ratio is too tall for preview") }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm,
            width: 2 * eyeWidth, height: eyeHeight, mipmapped: false)
        descriptor.usage = .renderTarget
        descriptor.storageMode = .shared
        guard let target = device.makeTexture(descriptor: descriptor), let command = inference.queue.makeCommandBuffer() else {
            throw INSVError.invalid("Could not allocate the stereo preview target")
        }
        let range = try renderer.prepareStereoDepth(depth.texture, commandBuffer: command)
        let encoder = try INSVDepthInference.renderEncoder(target: target, on: command)
        for eye in 0..<2 {
            encoder.setViewport(MTLViewport(originX: Double(eye * eyeWidth), originY: 0,
                                            width: Double(eyeWidth), height: Double(eyeHeight), znear: 0, zfar: 1))
            let shift = (eye == 0 ? -0.5 : 0.5) * disparity
            renderer.encode(pair, calibration: source.calibration, viewToBody: body, fov: fov,
                            stereo: INSVStereoEye(depth: depth.texture, range: range, presentationTime: pair.time, shift: shift),
                            encoder: encoder)
        }
        encoder.endEncoding()
        try await INSVDepthInference.complete(command)
        withExtendedLifetime((depth, pair)) {}
        try INSVCommand.writePNG(target, destination: output)
        print(String(format: "PTS %.6f s, model %d×%d → %d×%d, Core ML %.2f ms, stereo GPU %.2f ms, max disparity %.1f%%",
                     pair.time, width, height, depth.texture.width, depth.texture.height, depth.seconds * 1000,
                     (command.gpuEndTime - command.gpuStartTime) * 1000, disparity * 100))
    }
}
