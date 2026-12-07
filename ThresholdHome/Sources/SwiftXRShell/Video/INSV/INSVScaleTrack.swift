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

    static func run(source: INSVPlayback, sidecar: URL, stride: Int, device: any MTLDevice) async throws {
        guard let motion = source.motion else { throw INSVError.invalid("The scale track needs the camera's motion record") }
        let reader = try INSVDepthReader(directory: sidecar)
        let manifest = reader.manifest
        guard manifest.valueFormat == INSVDepthSidecar.scaledInverseDepth else {
            throw INSVError.invalid("The scale track needs a sidecar of raw DA360 disparity (\(INSVDepthSidecar.scaledInverseDepth))")
        }
        guard manifest.isComplete else { throw INSVError.invalid("Finish the sidecar before fitting its scale track") }
        print("Checking the recording")
        try await reader.verifyRecording(source.metadata.url)
        let fixes = try gps(source.metadata)
        let chosen = Swift.stride(from: 0, to: manifest.frames.count, by: stride).map { manifest.frames[$0] }
        let frames = chosen.map { ScaleTrack.Frame(time: $0.ptsSeconds, gpsVelocity: velocity(fixes, at: $0.ptsSeconds)) }

        let engine = try ReprojectionEngine(device: device)
        guard let queue = device.makeCommandQueue() else { throw INSVError.invalid("Could not create a Metal command queue") }
        let renderer = try INSVRenderer(device: device, pixelFormat: .bgra8Unorm)
        let atlasToCamera = simd_float3x3(INSVMotion.a1Mounting) * simd_float3x3(diagonal: SIMD3(1, -1, -1))
        // The playback convention (INSVReprojection.prepare): atlas → upright body → world.
        let uprightFromAtlas = simd_quatf(ix: 1, iy: 0, iz: 0, r: 0) * motion.mounting.inverse * reader.atlasToBody

        // Observations are built in clip order, so the decoder only ever moves forward.
        let interval = source.frameInterval
        _ = source.decoder.request(time: frames[0].time, seeking: true)
        var previous = -Double.infinity
        var loaded: [Int: SourceObservation] = [:]
        func observation(_ i: Int) async throws -> SourceObservation {
            if let o = loaded[i] { return o }
            let entry = chosen[i]
            let pair = try await INSVDepthSidecar.frame(source, at: entry.ptsSeconds, after: previous)
            guard abs(pair.time - entry.ptsSeconds) < 0.45 * interval else {
                throw INSVError.invalid(String(format: "Could not decode the frame at %.6f s", entry.ptsSeconds))
            }
            previous = pair.time
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: manifest.width,
                                                                      height: manifest.height, mipmapped: false)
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
            let depth = try await reader.read(entry).textures(on: device).depth
            let attitude = INSVReprojection.engineOrientation(motion.interpolated(at: motion.midExposure(pair.time)).attitude)
            let o = SourceObservation(color: color, depth: depth, depthEncoding: .naturalInverseDepth,
                                      pose: Pose(orientation: simd_normalize(attitude * uprightFromAtlas), position: .zero),
                                      projection: .fullEquirectangular, timestamp: pair.time, sourceID: "INSV scale track")
            loaded[i] = o
            return o
        }
        // ScaleTrack.measure asks for frames i - 1, i, i + 1 in turn; preload each one ahead of it.
        let started = CACurrentMediaTime()
        for i in 0..<min(2, frames.count) { _ = try await observation(i) }
        var samples: [ScaleTrackSample] = []
        for i in 1..<max(1, frames.count - 1) {
            _ = try await observation(i + 1)
            loaded[i - 2] = nil
            let window = [i - 1, i, i + 1].map { loaded[$0]! }
            // Measure the one sample at the centre of a three-frame window.
            var sample = try ScaleTrack.measure(frames: [frames[i - 1], frames[i], frames[i + 1]],
                                                observation: { window[$0] }, engine: engine, queue: queue)[0]
            sample.index = i
            samples.append(sample)
            if i == 1 || i.isMultiple(of: 50) {
                print(String(format: "Scale track sample %d/%d at %.2f s: GPS %@, relative %@ (%.1f s)", i, frames.count - 2,
                             frames[i].time, sample.gpsScale.map { String(format: "%.0f", $0) } ?? "–",
                             sample.relativeNext.map { String(format: "%.3f", $0) } ?? "–", CACurrentMediaTime() - started))
            }
        }
        let fit = ScaleTrack.fit(samples, count: frames.count)
        let times = frames.map(\.time)
        var updated = manifest
        for k in updated.frames.indices {
            let s = ScaleTrack.interpolate(times: times, logScale: fit.logScale, at: updated.frames[k].ptsSeconds)
            updated.frames[k].inverseDepthScale = Float(1 / s)
        }
        let scales = fit.logScale.map(exp)
        updated.scaleTrack = INSVDepthSidecar.ScaleTrackSummary(samples: frames.count, sampleStride: stride, gpsRows: fit.gpsRows,
                                     gpsDownweighted: fit.gpsDownweighted, relativeRows: fit.relativeRows,
                                     relativeDownweighted: fit.relativeDownweighted,
                                     minimumScale: scales.min() ?? 0, maximumScale: scales.max() ?? 0)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(samples).write(to: sidecar.appendingPathComponent("scale-track-samples.json"), options: .atomic)
        try encoder.encode(updated).write(to: sidecar.appendingPathComponent("manifest.json"), options: .atomic)
        print(String(format: "Scale track: %d samples, %d GPS (%d down-weighted), %d relative (%d down-weighted); s %.0f–%.0f; %.1f s",
                     frames.count, fit.gpsRows, fit.gpsDownweighted, fit.relativeRows, fit.relativeDownweighted,
                     scales.min() ?? 0, scales.max() ?? 0, CACurrentMediaTime() - started))
    }
}
#endif
