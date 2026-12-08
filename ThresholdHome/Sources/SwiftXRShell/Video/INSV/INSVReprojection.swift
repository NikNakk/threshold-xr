#if canImport(DepthReprojectionCore)
import DepthReprojectionCore
import Foundation
import Metal
import simd
import SwiftXR

/// First shared-engine path for sidecars with an explicit inverse-range calibration.
@MainActor
final class INSVReprojection {
    let atlasToBody: simd_quatf
    let engine: ReprojectionEngine
    let stitcher: INSVRenderer
    private let motion: INSVMotion
    private let scale: Float
    private let offset: Float
    private let overlay: MTLRenderPipelineState

    init(device: MTLDevice, destinationFormat: MTLPixelFormat, motion: INSVMotion, atlasToBody: simd_quatf,
         scale: Float, offset: Float, tearThreshold: Float?) throws {
        self.motion = motion
        self.atlasToBody = atlasToBody
        self.scale = scale
        self.offset = offset
        engine = try ReprojectionEngine(device: device)
        // Sidecar depth comes from a monocular model, whose edges are ramps two or three texels wide.
        // The engine's default tear threshold (0.06, for exact depth) cuts such a ramp in several
        // places and leaves loose pieces at in-between depths, seen as fragments around near objects.
        // Sidecars record the threshold that suits their depth; ones that predate it are all model depth.
        engine.connectivityOptions.tearThreshold = tearThreshold ?? INSVDepthSidecar.modelTearThreshold
        // Diagnostic overrides of how ingest tears depth edges, for comparing settings on real footage.
        let environment = ProcessInfo.processInfo.environment
        if let r = environment["THRESHOLD_INSV_SNAP_RADIUS"].flatMap(Int.init) { engine.connectivityOptions.snapRadius = r }
        if let t = environment["THRESHOLD_INSV_SNAP_THRESHOLD"].flatMap(Float.init) { engine.connectivityOptions.snapThreshold = t }
        if let t = environment["THRESHOLD_INSV_TEAR_THRESHOLD"].flatMap(Float.init) { engine.connectivityOptions.tearThreshold = t }
        stitcher = try INSVRenderer(device: device, pixelFormat: .bgra8Unorm_srgb)
        let linearOutput = destinationFormat == .bgra8Unorm_srgb || destinationFormat == .rgba8Unorm_srgb
        let library = try device.makeLibrary(source: """
            #include <metal_stdlib>
            using namespace metal;
            struct Vertex { float4 p [[position]]; float2 uv; };
            vertex Vertex reprojected_vertex(uint i [[vertex_id]]) {
                const float2 points[] = { float2(-1,-1), float2(3,-1), float2(-1,3) };
                const float2 p = points[i];
                return { float4(p, 0, 1), float2(0.5, -0.5) * p + 0.5 };
            }
            fragment half4 reprojected_fragment(Vertex in [[stage_in]], texture2d<half, access::read> image [[texture(0)]]) {
                uint2 size(image.get_width(), image.get_height());
                const half4 sample = image.read(min(uint2(in.uv * float2(size)), size - 1));
                if (\(linearOutput ? "true" : "false")) return sample;
                const float3 rgb = max(float3(sample.rgb), 0.0);
                const float3 srgb = select(1.055 * pow(rgb, float3(1.0 / 2.4)) - 0.055,
                                          12.92 * rgb, rgb <= 0.0031308);
                return half4(half3(srgb), sample.a);
            }
            """, options: nil)
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = library.makeFunction(name: "reprojected_vertex")
        descriptor.fragmentFunction = library.makeFunction(name: "reprojected_fragment")
        let color = descriptor.colorAttachments[0]!
        color.pixelFormat = destinationFormat
        color.isBlendingEnabled = true
        color.sourceRGBBlendFactor = .sourceAlpha
        color.destinationRGBBlendFactor = .oneMinusSourceAlpha
        color.sourceAlphaBlendFactor = .one
        color.destinationAlphaBlendFactor = .oneMinusSourceAlpha
        overlay = try device.makeRenderPipelineState(descriptor: descriptor)
    }

    func physicalOrientation(at pts: Double) -> simd_quatf {
        let attitude = motion.interpolated(at: motion.midExposure(pts)).attitude
        return Self.engineOrientation(attitude)
    }

    nonisolated static func engineOrientation(_ q: simd_quatf) -> simd_quatf {
        simd_quatf(ix: q.imag.x, iy: -q.imag.y, iz: -q.imag.z, r: q.real)
    }

    /// The lens path takes colour from the fisheyes, so the engine only needs a placeholder: its
    /// ingest reads depth alone, and with ray offsets the warp never samples colour.
    private lazy var placeholderColor: MTLTexture = {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm_srgb, width: 1, height: 1, mipmapped: false)
        descriptor.storageMode = .private
        descriptor.usage = [.renderTarget, .shaderRead]
        return engine.device.makeTexture(descriptor: descriptor)!
    }()

    /// `inverseDepthScale` is the sidecar frame's own scale, applied before the playback scale and offset.
    func prepare(_ pair: INSVFramePair, calibration: INSVCalibration, depth: MTLTexture, confidence: MTLTexture,
                 inverseDepthScale: Float = 1, stitchColor: Bool? = nil, command: MTLCommandBuffer) throws -> PreparedObservation {
        let encoding = DepthEncoding.inverseDepth(measure: .radial, scale: scale * inverseDepthScale, offset: offset)
        let atlas = try (stitchColor ?? !rayOffsets) ? stitch(pair, calibration: calibration, command: command) : placeholderColor
        let basis = simd_quatf(ix: 1, iy: 0, iz: 0, r: 0)
        let uprightFromAtlas = basis * motion.mounting.inverse * atlasToBody
        let orientation = simd_normalize(physicalOrientation(at: pair.time) * uprightFromAtlas)
        let observation = SourceObservation(color: atlas, depth: depth, depthEncoding: encoding, pose: Pose(orientation: orientation),
            projection: .fullEquirectangular, timestamp: pair.time, sourceID: "INSV", confidence: confidence, confidenceThreshold: 1 / 255)
        command.addCompletedHandler { _ in withExtendedLifetime(pair) {} }
        return try engine.prepare(observation, commandBuffer: command)
    }

    private func stitch(_ pair: INSVFramePair, calibration: INSVCalibration, command: MTLCommandBuffer) throws -> MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm_srgb, width: 2048,
                                                                  height: 1024, mipmapped: false)
        descriptor.storageMode = .private
        descriptor.usage = [.renderTarget, .shaderRead]
        guard let atlas = engine.device.makeTexture(descriptor: descriptor) else {
            throw INSVError.invalid("Could not allocate the INSV colour atlas")
        }
        try stitcher.prepare(pair, calibration: calibration, commandBuffer: command)
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = atlas
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store
        guard let encoder = command.makeRenderCommandEncoder(descriptor: pass) else {
            throw INSVError.invalid("Could not encode the INSV colour atlas")
        }
        stitcher.encode(pair, calibration: calibration, viewToBody: simd_float3x3(atlasToBody),
                        fov: .zero, panorama: true, encoder: encoder)
        encoder.endEncoding()
        return atlas
    }

    /// The warp outputs source-ray offsets, and the lenses are sampled along them at full resolution
    /// (`INSVRenderer.encode(rayOffsets:)`). `THRESHOLD_INSV_DEPTH_COLOR=atlas` keeps the earlier path:
    /// colour resampled from the 2048×1024 stitched atlas.
    let rayOffsets = ProcessInfo.processInfo.environment["THRESHOLD_INSV_DEPTH_COLOR"] != "atlas"

    func warp(_ primary: PreparedObservation, target: TargetView, rayOffsets: Bool? = nil,
              command: MTLCommandBuffer) throws -> MTLTexture {
        // Calibrated direct video remains visible in uncovered pixels. Extrapolating
        // an invalid sidecar region would instead paint fabricated colour over it.
        var options = SynthesisOptions()
        options.backgroundExtrapolation = false
        options.fallbackFill = false
        options.outputSourceRayOffsets = rayOffsets ?? self.rayOffsets
        // Ray offsets take the engine's slim primary-only pass. Each eye's output is consumed by that
        // eye's fisheye pass before the next eye is warped into the same texture.
        if options.outputSourceRayOffsets {
            return try engine.synthesizeColor(target: target, primary: primary, options: options, commandBuffer: command)
        }
        return try engine.synthesize(target: target, primary: primary, options: options, commandBuffer: command).color
    }

    func present(_ texture: MTLTexture, encoder: MTLRenderCommandEncoder) {
        encoder.setCullMode(.none)
        encoder.setRenderPipelineState(overlay)
        encoder.setFragmentTexture(texture, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
    }
}

@MainActor
final class INSVReprojectionPlayback {
    let renderer: INSVReprojection
    private var reader: INSVDepthReader
    private let directory: URL
    private let tolerance: Double
    /// A sidecar still being generated (or rescaled by its scale track) is reread when its manifest
    /// changes; frames it does not list yet play as direct video.
    private var manifestDate: Date?
    private var nextManifestCheck = 0.0
    private var reload: Task<Void, Never>?
    private var load: Task<Void, Never>?
    private var requestedTime: Double?
    private var generation: Int?
    private var ready: (time: Double, depth: MTLTexture, confidence: MTLTexture, scale: Float)?
    private var cached: (time: Double, prepared: PreparedObservation, command: MTLCommandBuffer)?
    private var origin: SIMD3<Float>?

    private init(renderer: INSVReprojection, reader: INSVDepthReader, directory: URL, tolerance: Double) {
        self.renderer = renderer
        self.reader = reader
        self.directory = directory
        self.tolerance = tolerance
        manifestDate = Self.manifestDate(directory)
    }

    deinit {
        load?.cancel()
        reload?.cancel()
    }

    private nonisolated static func manifestDate(_ directory: URL) -> Date? {
        try? directory.appendingPathComponent("manifest.json").resourceValues(forKeys: [.contentModificationDateKey])
            .contentModificationDate
    }

    /// At most every 2 s, off the render thread: reopen the sidecar if its manifest changed, keeping
    /// the new reader only if it describes the same recording and layout.
    private func reloadIfChanged() {
        let now = ProcessInfo.processInfo.systemUptime
        guard reload == nil, now >= nextManifestCheck else { return }
        nextManifestCheck = now + 2
        let directory = self.directory, known = manifestDate, current = reader.manifest
        reload = Task { [weak self] in
            let result = await Task.detached(priority: .utility) { () -> (INSVDepthReader, Date)? in
                guard let date = Self.manifestDate(directory), date != known,
                      let fresh = try? INSVDepthReader(directory: directory) else { return nil }
                let m = fresh.manifest
                guard m.videoSHA256 == current.videoSHA256, m.valueFormat == current.valueFormat,
                      m.width == current.width, m.height == current.height,
                      m.atlasToCameraQuaternionXYZW == current.atlasToCameraQuaternionXYZW else {
                    print("[INSV] Spherical depth sidecar changed to another recording or layout; keeping the earlier one")
                    return nil
                }
                return (fresh, date)
            }.value
            guard let self else { return }
            if let (fresh, date) = result {
                if fresh.manifest.frames.count != self.reader.manifest.frames.count {
                    print("[INSV] Spherical depth sidecar now lists \(fresh.manifest.frames.count) frames\(fresh.manifest.isComplete ? " (complete)" : "")")
                }
                self.reader = fresh
                self.manifestDate = date
            }
            self.reload = nil
        }
    }

    static func openIfRequested(source: INSVPlayback, device: MTLDevice, destinationFormat: MTLPixelFormat) async throws -> INSVReprojectionPlayback? {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["THRESHOLD_INSV_DEPTH_SIDECAR"] else { return nil }
        return try await open(directory: URL(fileURLWithPath: path, isDirectory: true), source: source, device: device,
                              destinationFormat: destinationFormat,
                              scale: env["THRESHOLD_INSV_DEPTH_SCALE"].flatMap(Float.init),
                              offset: env["THRESHOLD_INSV_DEPTH_OFFSET"].flatMap(Float.init))
    }

    /// `scale` and `offset` map stored values to inverse metres after each frame's own scale; scaled
    /// sidecars need neither (1 and 0), earlier ones need both.
    static func open(directory: URL, source: INSVPlayback, device: MTLDevice, destinationFormat: MTLPixelFormat,
                     scale: Float? = nil, offset: Float? = nil) async throws -> INSVReprojectionPlayback {
        let reader = try INSVDepthReader(directory: directory)
        let scaled = reader.manifest.valueFormat == INSVDepthSidecar.scaledInverseDepth
        guard let scale = scale ?? (scaled ? 1 : nil), scale.isFinite, scale > 0,
              let offset = offset ?? (scaled ? 0 : nil), offset.isFinite,
              let motion = source.motion else {
            throw INSVError.invalid("INSV reprojection needs physical motion and, for this sidecar, an explicit inverse-depth scale and offset")
        }
        try await reader.verifyRecording(source.metadata.url)
        let renderer = try INSVReprojection(device: device, destinationFormat: destinationFormat, motion: motion,
                                            atlasToBody: reader.atlasToBody, scale: scale, offset: offset,
                                            tearThreshold: reader.manifest.tearThreshold)
        return INSVReprojectionPlayback(renderer: renderer, reader: reader, directory: directory,
                                        tolerance: 0.45 * source.frameInterval)
    }

    func recenter() { origin = nil }

    func prepare(_ pair: INSVFramePair, calibration: INSVCalibration, seekGeneration: Int,
                 command: MTLCommandBuffer) throws -> PreparedObservation? {
        reloadIfChanged()
        if generation != seekGeneration {
            load?.cancel()
            load = nil
            generation = seekGeneration
            requestedTime = nil
            ready = nil
            cached = nil
        }
        if let cached, cached.time == pair.time,
           cached.command.status.rawValue >= MTLCommandBufferStatus.committed.rawValue, cached.command.status != .error {
            return cached.prepared
        }
        guard let entry = reader.nearestFrame(to: pair.time, tolerance: tolerance) else { return nil }
        if let ready, ready.time == entry.ptsSeconds {
            let prepared = try renderer.prepare(pair, calibration: calibration, depth: ready.depth, confidence: ready.confidence,
                                                inverseDepthScale: ready.scale, command: command)
            cached = (pair.time, prepared, command)
            if let next = reader.following(entry) { request(next, seekGeneration: seekGeneration) }
            return prepared
        }
        request(entry, seekGeneration: seekGeneration)
        return nil
    }

    private func request(_ entry: INSVDepthSidecar.Manifest.Frame, seekGeneration: Int) {
        guard requestedTime != entry.ptsSeconds, load == nil else { return }
        requestedTime = entry.ptsSeconds
        let reader = self.reader, device = renderer.engine.device
        load = Task { [weak self] in
            do {
                let samples = try await reader.read(entry)
                guard !Task.isCancelled, let self, self.generation == seekGeneration else { return }
                let loaded = try samples.textures(on: device)
                self.ready = (entry.ptsSeconds, loaded.depth, loaded.confidence, entry.inverseDepthScale ?? 1)
            } catch {
                if !Task.isCancelled { print("[INSV] Spherical depth frame unavailable: \(error)") }
            }
            guard !Task.isCancelled, let self, self.generation == seekGeneration else { return }
            self.load = nil
        }
    }

    func target(frame: XRFrame, eye: Int, primary: PreparedObservation, worldToBody: simd_float3x3,
                width: Int, height: Int) -> TargetView {
        func position(_ view: XRView) -> SIMD3<Float> {
            let p = view.pose.position
            return SIMD3(p.x, p.y, p.z)
        }
        if origin == nil { origin = 0.5 * (position(frame.views[0]) + position(frame.views[1])) }
        let toRecording = primary.observation.pose.orientation * renderer.atlasToBody.inverse * simd_quatf(worldToBody)
        let view = frame.views[eye]
        let pose = Pose(orientation: simd_normalize(toRecording * VideoProjectionAnchor.orientation(of: view)),
                        position: toRecording.act(position(view) - origin!))
        let fov = view.fov
        let projection = ProjectionModel.perspective(tanLeft: tan(fov.angleLeft), tanRight: tan(fov.angleRight),
                                                     tanDown: tan(fov.angleDown), tanUp: tan(fov.angleUp))
        return TargetView(pose: pose, projection: projection, width: width, height: height)
    }
}
#endif
