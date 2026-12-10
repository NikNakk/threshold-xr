#if canImport(DepthReprojectionCore)
import DepthReprojectionCore
import Foundation
import Metal
import QuartzCore
import simd

/// Metric scale track for a DA360 sidecar written by `INSVDepthSidecar.generate`: measures DA360's scale
/// against the camera's GPS every few frames, fits s(t) (`ScaleTrack` in the depth engine), and rewrites
/// each frame's `inverseDepthScale` as 1 / s(t). Depth data is not touched. Ported from the depth
/// project's tools/scale_track.py and prepare_real_clip.py (docs/04-results.md section 39).
@MainActor
enum INSVScaleTrack {
    struct GPSFix {
        let time: Double
        let speed: Double
        let track: Double
        let altitude: Double
    }


    /// The trailer's GPS record (id 7): 53-byte entries of u64 unix seconds, u16 milliseconds, fix,
    /// f64 latitude, N/S, f64 longitude, E/W, f64 speed (m/s), f64 track (degrees), f64 altitude (m).
    /// Times are relative to the first entry, which lands at the start of the recording.
    static func gps(_ metadata: INSVMetadata) throws -> [GPSFix] {
        guard let record = metadata.record(7) else { throw INSVError.invalid("The recording has no GPS record") }
        let data = try record.read(from: metadata.url, limit: 64 << 20)
        var fixes: [GPSFix] = []
        var origin: Double?
        var k = 0
        while k + 53 <= data.count {
            let seconds = Double(data.insvLE(k, as: UInt64.self)) + Double(data.insvLE(k + 8, as: UInt16.self)) / 1000
            func double(_ offset: Int) -> Double { Double(bitPattern: data.insvLE(k + offset, as: UInt64.self)) }
            let time = seconds - (origin ?? seconds)
            origin = origin ?? seconds
            fixes.append(GPSFix(time: time, speed: double(29), track: double(37), altitude: double(45)))
            k += 53
        }
        guard fixes.count >= 2 else { throw INSVError.invalid("The recording has too little GPS") }
        return fixes
    }

    /// East, north and up velocity at video time t: speed and unwrapped track interpolated, climb from
    /// the altitude a few fixes either side.
    static func velocity(_ fixes: [GPSFix], at t: Double) -> SIMD3<Float> {
        let times = fixes.map(\.time)
        var unwrapped: [Double] = []
        for fix in fixes {
            guard let last = unwrapped.last else { unwrapped.append(fix.track); continue }
            var value = fix.track
            while value - last > 180 { value -= 360 }
            while value - last < -180 { value += 360 }
            unwrapped.append(value)
        }
        func interpolate(_ values: [Double]) -> Double {
            if t <= times[0] { return values[0] }
            if t >= times[times.count - 1] { return values[values.count - 1] }
            let next = times.firstIndex { $0 >= t }!
            let f = (t - times[next - 1]) / (times[next] - times[next - 1])
            return values[next - 1] + f * (values[next] - values[next - 1])
        }
        let speed = interpolate(fixes.map(\.speed)), track = interpolate(unwrapped) * .pi / 180
        let n = fixes.count
        let k = min(max(times.firstIndex { $0 >= t } ?? n, 1), n - 1)
        let high = min(k + 1, n - 1), low = max(k - 2, 0)
        let climb = (fixes[high].altitude - fixes[low].altitude) / (times[high] - times[low])
        return SIMD3(Float(speed * sin(track)), Float(speed * cos(track)), Float(climb))
    }

    /// Every this many sidecar frames, one scale-track sample (section 39's default).
    nonisolated static let defaultSampleStride = 5
    nonisolated static let samplesFile = "scale-track-samples.json"

    /// The track built frame by frame, as depth arrives: each sample is measured once the sample frame
    /// after it exists, and `fit` refits the whole track so far (milliseconds). Frames newer than the last
    /// sample hold its scale. Replayed on the coast clip, the newest frame's scale is within 1.2% of the
    /// final track at the median (18% at worst), and 5 s behind it within 1.5%.
    @MainActor
    final class Live {
        let sampleStride: Int
        private let source: INSVPlayback
        private let motion: INSVMotion
        private let fixes: [GPSFix]
        private let device: any MTLDevice
        private let engine: ReprojectionEngine
        private let queue: any MTLCommandQueue
        private let renderer: INSVRenderer
        private let atlasToCamera: simd_float3x3
        private let uprightFromAtlas: simd_quatf
        private(set) var frames: [ScaleTrack.Frame] = []
        private(set) var samples: [ScaleTrackSample] = []
        private var window: [Int: SourceObservation] = [:]
        private(set) var measureSeconds = 0.0

        /// Nil (with the reason printed) when the recording has no motion or GPS record, or it is turned off.
        static func make(source: INSVPlayback, atlasToBody: simd_quatf, sampleStride: Int, device: any MTLDevice) -> Live? {
            // THRESHOLD_INSV_SCALE_TRACK=off leaves the provisional scale (for measuring the track's cost).
            if ProcessInfo.processInfo.environment["THRESHOLD_INSV_SCALE_TRACK"] == "off" {
                print("Scale track off: keeping the provisional depth scale")
                return nil
            }
            guard let motion = source.motion else {
                print("No motion record: keeping the provisional depth scale")
                return nil
            }
            do {
                return try Live(source: source, motion: motion, fixes: gps(source.metadata), atlasToBody: atlasToBody,
                                sampleStride: sampleStride, device: device)
            } catch {
                print("No usable GPS (\(error.localizedDescription)): keeping the provisional depth scale")
                return nil
            }
        }

        private init(source: INSVPlayback, motion: INSVMotion, fixes: [GPSFix], atlasToBody: simd_quatf,
                     sampleStride: Int, device: any MTLDevice) throws {
            guard let queue = device.makeCommandQueue() else { throw INSVError.invalid("Could not create a Metal command queue") }
            self.source = source
            self.motion = motion
            self.fixes = fixes
            self.sampleStride = sampleStride
            self.device = device
            self.queue = queue
            engine = try ReprojectionEngine(device: device)
            renderer = try INSVRenderer(device: device, pixelFormat: .bgra8Unorm)
            atlasToCamera = simd_float3x3(INSVMotion.a1Mounting) * simd_float3x3(diagonal: SIMD3(1, -1, -1))
            // The playback convention (INSVReprojection.prepare): atlas → upright body → world.
            uprightFromAtlas = simd_quatf(ix: 1, iy: 0, iz: 0, r: 0) * motion.mounting.inverse * atlasToBody
        }

        /// Restores samples measured by an earlier run (their frame times must match).
        func restore(_ earlier: [ScaleTrackSample], frameTimes: [Double]) {
            frames = frameTimes.map { ScaleTrack.Frame(time: $0, gpsVelocity: velocity(fixes, at: $0)) }
            samples = earlier.filter { $0.index > 0 && $0.index < frames.count - 1 }
        }

        /// Adds the next sample frame: its decoded pair and its raw disparity (sidecar layout). Measures the
        /// sample before it once its neighbours exist; a restored track first needs its last two frames re-added.
        func add(_ pair: INSVFramePair, depth: any MTLTexture, replacing index: Int? = nil) async throws {
            let i = index ?? frames.count
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: depth.width,
                                                                      height: depth.height, mipmapped: false)
            descriptor.usage = [.renderTarget, .shaderRead]
            descriptor.storageMode = .private
            guard let color = device.makeTexture(descriptor: descriptor), let command = queue.makeCommandBuffer() else {
                throw INSVError.invalid("Could not allocate the scale-track colour")
            }
            try renderer.prepare(pair, calibration: source.calibration, commandBuffer: command)
            let encoder = try INSVDepthInference.renderEncoder(target: color, on: command)
            renderer.encode(pair, calibration: source.calibration, viewToBody: atlasToCamera, fov: .zero, panorama: true, encoder: encoder)
            encoder.endEncoding()
            try await INSVDepthInference.complete(command)
            let attitude = INSVReprojection.engineOrientation(motion.interpolated(at: motion.midExposure(pair.time)).attitude)
            window[i] = SourceObservation(color: color, depth: depth, depthEncoding: .naturalInverseDepth,
                                          pose: Pose(orientation: simd_normalize(attitude * uprightFromAtlas), position: .zero),
                                          projection: .fullEquirectangular, timestamp: pair.time, sourceID: "INSV scale track")
            window[i - 3] = nil
            guard index == nil else { return }
            frames.append(ScaleTrack.Frame(time: pair.time, gpsVelocity: velocity(fixes, at: pair.time)))
            guard i >= 2, let a = window[i - 2], let b = window[i - 1], let c = window[i] else { return }
            let started = CACurrentMediaTime()
            var sample = try ScaleTrack.measure(frames: Array(frames[(i - 2)...i]), observation: { [a, b, c][$0] },
                                                engine: engine, queue: queue)[0]
            measureSeconds += CACurrentMediaTime() - started
            sample.index = i - 1
            samples.append(sample)
        }

        struct Result {
            let times: [Double]
            let logScale: [Double]
            let summary: INSVDepthSidecar.ScaleTrackSummary
        }

        /// The track so far; nil until there is a sample with GPS.
        func fit() -> Result? {
            guard samples.contains(where: { $0.gpsScale != nil }) else { return nil }
            let fit = ScaleTrack.fit(samples, count: frames.count)
            let scales = fit.logScale.map(exp)
            return Result(times: frames.map(\.time), logScale: fit.logScale, summary: .init(
                samples: frames.count, sampleStride: sampleStride, gpsRows: fit.gpsRows, gpsDownweighted: fit.gpsDownweighted,
                relativeRows: fit.relativeRows, relativeDownweighted: fit.relativeDownweighted,
                minimumScale: scales.min() ?? 0, maximumScale: scales.max() ?? 0))
        }
    }

    /// Fits a finished sidecar's track from scratch (for sidecars generated without one, or to refit).
    static func run(source: INSVPlayback, sidecar: URL, stride: Int, device: any MTLDevice) async throws {
        let reader = try INSVDepthReader(directory: sidecar)
        let manifest = reader.manifest
        guard manifest.valueFormat == INSVDepthSidecar.scaledInverseDepth else {
            throw INSVError.invalid("The scale track needs a sidecar of raw DA360 disparity (\(INSVDepthSidecar.scaledInverseDepth))")
        }
        guard manifest.isComplete else { throw INSVError.invalid("Finish the sidecar before fitting its scale track") }
        print("Checking the recording")
        try await reader.verifyRecording(source.metadata.url)
        guard let live = Live.make(source: source, atlasToBody: reader.atlasToBody, sampleStride: stride, device: device) else {
            throw INSVError.invalid("The scale track needs the recording's motion and GPS")
        }
        let chosen = Swift.stride(from: 0, to: manifest.frames.count, by: stride).map { manifest.frames[$0] }
        let interval = source.frameInterval
        _ = source.decoder.request(time: chosen[0].ptsSeconds, seeking: true)
        var previous = -Double.infinity
        let started = CACurrentMediaTime()
        for (i, entry) in chosen.enumerated() {
            let pair = try await INSVDepthSidecar.frame(source, at: entry.ptsSeconds, after: previous)
            guard abs(pair.time - entry.ptsSeconds) < 0.45 * interval else {
                throw INSVError.invalid(String(format: "Could not decode the frame at %.6f s", entry.ptsSeconds))
            }
            previous = pair.time
            try await live.add(pair, depth: try await reader.read(entry).textures(on: device).depth)
            if i.isMultiple(of: 50), let sample = live.samples.last {
                print(String(format: "Scale track sample %d/%d at %.2f s: GPS %@, relative %@ (%.1f s)", sample.index,
                             chosen.count - 2, sample.time, sample.gpsScale.map { String(format: "%.0f", $0) } ?? "–",
                             sample.relativeNext.map { String(format: "%.3f", $0) } ?? "–", CACurrentMediaTime() - started))
            }
        }
        guard let result = live.fit() else { throw INSVError.invalid("No GPS measurements: the scale track cannot be fitted") }
        var updated = manifest
        apply(result, to: &updated)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(live.samples).write(to: sidecar.appendingPathComponent(samplesFile), options: .atomic)
        try encoder.encode(updated).write(to: sidecar.appendingPathComponent("manifest.json"), options: .atomic)
        let s = result.summary
        print(String(format: "Scale track: %d samples, %d GPS (%d down-weighted), %d relative (%d down-weighted); s %.0f–%.0f; %.1f s",
                     s.samples, s.gpsRows, s.gpsDownweighted, s.relativeRows, s.relativeDownweighted,
                     s.minimumScale, s.maximumScale, CACurrentMediaTime() - started))
    }

    /// Sets every frame's inverse-depth scale from the track (log-linear in time, held at the ends).
    static func apply(_ result: Live.Result, to manifest: inout INSVDepthSidecar.Manifest) {
        for k in manifest.frames.indices {
            let s = ScaleTrack.interpolate(times: result.times, logScale: result.logScale, at: manifest.frames[k].ptsSeconds)
            manifest.frames[k].inverseDepthScale = Float(1 / s)
        }
        manifest.scaleTrack = result.summary
    }
}
#endif
