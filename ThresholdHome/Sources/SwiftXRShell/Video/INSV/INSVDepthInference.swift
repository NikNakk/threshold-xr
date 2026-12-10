@preconcurrency import CoreML
import CoreVideo
import Metal
import QuartzCore
import simd

struct INSVDepthImage {
    let buffer: CVPixelBuffer
    let owner: CVMetalTexture
    let texture: any MTLTexture
    let seconds: Double

    func copyValues() throws -> [Float] {
        let status = CVPixelBufferLockBaseAddress(buffer, .readOnly)
        guard status == kCVReturnSuccess else { throw INSVError.invalid("Could not read predicted depth (\(status))") }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let memory = CVPixelBufferGetBaseAddress(buffer) else {
            throw INSVError.invalid("Predicted depth has no CPU-addressable backing")
        }
        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        let half = CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_OneComponent16Half
        var values = [Float](repeating: 0, count: width * height)
        for y in 0..<height {
            let row = memory.advanced(by: y * stride)
            if half {
                let depths = row.assumingMemoryBound(to: Float16.self)
                for x in 0..<width { values[y * width + x] = Float(depths[x]) }
            } else {
                let depths = row.assumingMemoryBound(to: Float.self)
                for x in 0..<width { values[y * width + x] = depths[x] }
            }
        }
        return values
    }
}

@MainActor
final class INSVDepthInference {
    let width: Int
    let height: Int
    let queue: any MTLCommandQueue
    private let model: MLModel
    private let features: MLDictionaryFeatureProvider
    private let options: MLPredictionOptions
    private let outputName: String
    private let color: (owner: CVMetalTexture, texture: any MTLTexture)
    private let cache: CVMetalTextureCache
    private let depthFormat: MTLPixelFormat

    init(modelURL: URL, device: any MTLDevice, computeUnits: MLComputeUnits = .all) async throws {
        let configuration = MLModelConfiguration()
        configuration.computeUnits = computeUnits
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
        let inputBuffer = try Self.pixelBuffer(width: width, height: height, format: inputImage.pixelFormatType)
        let depthBuffer = try Self.pixelBuffer(width: outputImage.pixelsWide, height: outputImage.pixelsHigh,
                                          format: outputImage.pixelFormatType)
        var optionalCache: CVMetalTextureCache?
        let status = CVMetalTextureCacheCreate(nil, nil, device, nil, &optionalCache)
        guard status == kCVReturnSuccess, let cache = optionalCache else {
            throw VideoSourceError.textureCacheCreationFailed(status)
        }
        let color = try Self.texture(for: inputBuffer, cache: cache, format: .bgra8Unorm, usage: .renderTarget)
        self.width = width
        self.height = height
        self.queue = queue
        self.color = color
        self.cache = cache
        self.depthFormat = depthFormat
        self.model = model
        features = try MLDictionaryFeatureProvider(dictionary: [input.name: MLFeatureValue(pixelBuffer: inputBuffer)])
        options = MLPredictionOptions()
        options.outputBackings = [prediction.name: depthBuffer]
        outputName = prediction.name
    }

    /// The caller consumes each result before the next prediction reuses its backing image.
    func predict(pair: INSVFramePair, calibration: INSVCalibration, renderer: INSVRenderer,
                 viewToBody: simd_float3x3, fov: SIMD4<Float>, panorama: Bool = false) async throws -> INSVDepthImage {
        guard let command = queue.makeCommandBuffer() else {
            throw INSVError.invalid("Could not create the inference input command")
        }
        try renderer.prepare(pair, calibration: calibration, commandBuffer: command)
        let encoder = try Self.renderEncoder(target: color.texture, on: command)
        renderer.encode(pair, calibration: calibration, viewToBody: viewToBody, fov: fov, panorama: panorama, encoder: encoder)
        encoder.endEncoding()
        try await Self.complete(command)
        let start = CACurrentMediaTime()
        let result = try await model.prediction(from: features, options: options)
        let seconds = CACurrentMediaTime() - start
        guard let image = result.featureValue(for: outputName)?.imageBufferValue else {
            throw INSVError.invalid("Core ML did not return the depth image")
        }
        let depth = try Self.texture(for: image, cache: cache, format: depthFormat, usage: .shaderRead)
        return INSVDepthImage(buffer: image, owner: depth.owner, texture: depth.texture, seconds: seconds)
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

    static func renderEncoder(target: any MTLTexture, on command: any MTLCommandBuffer) throws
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

    static func complete(_ command: any MTLCommandBuffer) async throws {
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
            command.addCompletedHandler { buffer in
                if let error = buffer.error { done.resume(throwing: error) } else { done.resume() }
            }
            command.commit()
        }
    }
}
