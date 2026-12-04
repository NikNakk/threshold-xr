@preconcurrency import CoreML
import CoreVideo
import Metal
import QuartzCore
import simd

/// Desktop experiment for image-to-image Core ML models that output relative inverse depth.
@MainActor
enum INSVStereoPreview {
    static func render(source: INSVPlayback, pair: INSVFramePair, modelURL: URL, output: URL,
                       disparity: Float, device: any MTLDevice) async throws {
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .all
        let compiled = if modelURL.pathExtension.lowercased() == "mlmodelc" { modelURL }
            else { try await MLModel.compileModel(at: modelURL) }
        let model = try await MLModel.load(contentsOf: compiled, configuration: configuration)
        let description = model.modelDescription
        guard description.inputDescriptionsByName.count == 1,
              let input = description.inputDescriptionsByName.values.first,
              let inputImage = input.imageConstraint, inputImage.pixelFormatType == kCVPixelFormatType_32BGRA,
              description.outputDescriptionsByName.count == 1,
              let prediction = description.outputDescriptionsByName.values.first,
              let outputImage = prediction.imageConstraint else {
            throw INSVError.invalid("Expected a Core ML model with a BGRA image input and one inverse-depth image output")
        }

        let depthFormat: MTLPixelFormat
        switch outputImage.pixelFormatType {
        case kCVPixelFormatType_OneComponent16Half: depthFormat = .r16Float
        case kCVPixelFormatType_OneComponent32Float: depthFormat = .r32Float
        default: throw INSVError.invalid("Expected Float16 or Float32 inverse-depth pixels")
        }
        let width = inputImage.pixelsWide
        let height = inputImage.pixelsHigh
        guard (16...4096).contains(width), (16...4096).contains(height),
              (16...4096).contains(outputImage.pixelsWide), (16...4096).contains(outputImage.pixelsHigh) else {
            throw INSVError.invalid("Unsupported model image dimensions")
        }
        guard let queue = device.makeCommandQueue() else { throw INSVError.invalid("Could not create Metal command queue") }
        let inputBuffer = try pixelBuffer(width: width, height: height, format: inputImage.pixelFormatType)
        let depthBuffer = try pixelBuffer(width: outputImage.pixelsWide, height: outputImage.pixelsHigh,
                                          format: outputImage.pixelFormatType)
        var optionalCache: CVMetalTextureCache?
        let status = CVMetalTextureCacheCreate(nil, nil, device, nil, &optionalCache)
        guard status == kCVReturnSuccess, let cache = optionalCache else {
            throw VideoSourceError.textureCacheCreationFailed(status)
        }
        let color = try texture(for: inputBuffer, cache: cache, format: .bgra8Unorm, usage: .renderTarget)
        let renderer = try INSVRenderer(device: device, pixelFormat: .bgra8Unorm, enableStereo: true)
        let body = simd_float3x3(source.bodyRotation(for: pair.time)) * simd_float3x3(diagonal: SIMD3(1, -1, -1))
        let horizontal = tan(Float.pi * 40 / 180)
        let vertical = horizontal * Float(height) / Float(width)
        let fov = SIMD4(-horizontal, horizontal, -vertical, vertical)

        guard let inputCommand = queue.makeCommandBuffer() else {
            throw INSVError.invalid("Could not create the inference input command")
        }
        try renderer.prepare(pair, calibration: source.calibration, commandBuffer: inputCommand)
        let inputEncoder = try renderEncoder(target: color.texture, on: inputCommand)
        renderer.encode(pair, calibration: source.calibration, viewToBody: body, fov: fov, encoder: inputEncoder)
        inputEncoder.endEncoding()
        try await complete(inputCommand)
        withExtendedLifetime(color) {}

        let features = try MLDictionaryFeatureProvider(dictionary: [input.name: MLFeatureValue(pixelBuffer: inputBuffer)])
        let options = MLPredictionOptions()
        options.outputBackings = [prediction.name: depthBuffer]
        let start = CACurrentMediaTime()
        let result = try await model.prediction(from: features, options: options)
        let inferenceTime = CACurrentMediaTime() - start
        guard let image = result.featureValue(for: prediction.name)?.imageBufferValue else {
            throw INSVError.invalid("Core ML did not return the depth image")
        }
        let depth = try texture(for: image, cache: cache, format: depthFormat, usage: .shaderRead)

        let eyeWidth = 1024
        let eyeHeight = max(1, Int((Double(eyeWidth) * Double(height) / Double(width)).rounded()))
        guard eyeHeight <= 4096 else { throw INSVError.invalid("The model's aspect ratio is too tall for preview") }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm,
            width: 2 * eyeWidth, height: eyeHeight, mipmapped: false)
        descriptor.usage = .renderTarget
        descriptor.storageMode = .shared
        guard let target = device.makeTexture(descriptor: descriptor), let command = queue.makeCommandBuffer() else {
            throw INSVError.invalid("Could not allocate the stereo preview target")
        }
        let range = try renderer.prepareStereoDepth(depth.texture, commandBuffer: command)
        let encoder = try renderEncoder(target: target, on: command)
        for eye in 0..<2 {
            encoder.setViewport(MTLViewport(originX: Double(eye * eyeWidth), originY: 0,
                                            width: Double(eyeWidth), height: Double(eyeHeight), znear: 0, zfar: 1))
            let shift = (eye == 0 ? -0.5 : 0.5) * disparity
            renderer.encode(pair, calibration: source.calibration, viewToBody: body, fov: fov,
                            stereo: INSVStereoEye(depth: depth.texture, range: range, presentationTime: pair.time, shift: shift),
                            encoder: encoder)
        }
        encoder.endEncoding()
        try await complete(command)
        withExtendedLifetime((depth, image, pair)) {}
        try INSVCommand.writePNG(target, destination: output)
        print(String(format: "PTS %.6f s, model %d×%d → %d×%d, Core ML %.2f ms, stereo GPU %.2f ms, max disparity %.1f%%",
                     pair.time, width, height, depth.texture.width, depth.texture.height, inferenceTime * 1000,
                     (command.gpuEndTime - command.gpuStartTime) * 1000, disparity * 100))
    }

    private static func pixelBuffer(width: Int, height: Int, format: OSType) throws -> CVPixelBuffer {
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey as String: [String: Int](),
                          kCVPixelBufferMetalCompatibilityKey as String: true] as CFDictionary
        var optionalBuffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(nil, width, height, format, attributes, &optionalBuffer)
        guard status == kCVReturnSuccess, let buffer = optionalBuffer else {
            throw INSVError.invalid("Could not allocate an IOSurface model image (\(status))")
        }
        return buffer
    }

    private static func texture(for buffer: CVPixelBuffer, cache: CVMetalTextureCache,
                                format: MTLPixelFormat, usage: MTLTextureUsage) throws
                                -> (owner: CVMetalTexture, texture: any MTLTexture) {
        let attributes = [kCVMetalTextureUsage as String: usage.rawValue] as CFDictionary
        var optionalView: CVMetalTexture?
        let status = CVMetalTextureCacheCreateTextureFromImage(nil, cache, buffer, attributes, format,
            CVPixelBufferGetWidth(buffer), CVPixelBufferGetHeight(buffer), 0, &optionalView)
        guard status == kCVReturnSuccess, let view = optionalView, let texture = CVMetalTextureGetTexture(view) else {
            throw VideoSourceError.textureCreationFailed(status)
        }
        return (view, texture)
    }

    private static func renderEncoder(target: any MTLTexture, on command: any MTLCommandBuffer) throws
                                      -> any MTLRenderCommandEncoder {
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store
        guard let encoder = command.makeRenderCommandEncoder(descriptor: pass) else {
            throw VideoRendererError.renderEncoderCreationFailed
        }
        return encoder
    }

    private static func complete(_ command: any MTLCommandBuffer) async throws {
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
            command.addCompletedHandler { buffer in
                if let error = buffer.error { done.resume(throwing: error) } else { done.resume() }
            }
            command.commit()
        }
    }
}
