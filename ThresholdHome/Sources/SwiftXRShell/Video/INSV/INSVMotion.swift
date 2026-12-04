// A1 axes, exposure timing and orientation conventions adapted from GyroView (MIT).
import Foundation
import simd

enum INSVStabilization: String, CaseIterable {
    case off = "Off"
    case follow = "Stabilized"
    case horizon = "Horizon"
    case direction = "Direction Lock"
}

struct INSVMotion: Sendable {
    struct Pose: Sendable {
        let time: Double
        let attitude: simd_quatf
        let follow: simd_quatf
    }

    static let identity = simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
    // Upright viewing frame (right/down/forward) to A1 camera body. Lens zero points up.
    static let a1Mounting = simd_quatf(simd_float3x3(columns: (
        SIMD3(0, 1, 0), SIMD3(0, 0, -1), SIMD3(-1, 0, 0)
    )))
    let poses: [Pose]
    let exposures: [Exposure]
    let useExposureClock: Bool
    let firstVideoTime: Double
    let frameInterval: Double
    let mounting: simd_quatf

    struct Exposure: Sendable {
        let time: Double
        let duration: Double
    }

    static func a1IMUToBody(_ value: SIMD3<Float>) -> SIMD3<Float> {
        SIMD3(-value.z, -value.x, value.y)
    }

    static func read(_ metadata: INSVMetadata, firstVideoTime: Double, frameInterval: Double,
                     duration: Double) throws -> Self? {
        guard metadata.isA1, metadata.info.integer(62) == 1,
              let origin = metadata.info.integer(24),
              let record = metadata.record(3), record.size >= 40, record.size % 20 == 0,
              let config = metadata.info.message(65),
              let accelRange = config.integer(1), let gyroRange = config.integer(2),
              (1...128).contains(accelRange), (1...16000).contains(gyroRange) else { return nil }
        let bytes = try record.read(from: metadata.url, limit: 64 << 20)
        let offset = metadata.info.integer(29) == 1 ? (metadata.info.double(28) ?? 0) / 1000 : 0
        guard offset.isFinite, abs(offset) <= 1 else { return nil }
        let mounting = a1Mounting
        let fromBody = mounting.inverse
        func vector(_ start: Int, scale: Float) -> SIMD3<Float> {
            let raw = SIMD3<Float>(Float(bytes.insvLE(start, as: UInt16.self)),
                                   Float(bytes.insvLE(start + 2, as: UInt16.self)),
                                   Float(bytes.insvLE(start + 4, as: UInt16.self)))
            return fromBody.act(a1IMUToBody((raw - 32768) * scale))
        }

        let accelScale = Float(accelRange) / 32768
        let gyroScale = Float(gyroRange) * .pi / (180 * 32768)
        let down = SIMD3<Float>(0, 1, 0)
        let sampleCount = bytes.count / 20
        let firstStamp: UInt64 = bytes.insvLE(0)
        let lastStamp: UInt64 = bytes.insvLE(bytes.count - 20)
        let averageStep = seconds(lastStamp, from: firstStamp) / Double(sampleCount - 1)
        let window = (0.0001...0.02).contains(averageStep)
            ? min(sampleCount, Int((0.5 / averageStep).rounded())) : min(sampleCount, 500)
        // Find the calmest half-second. The clip can start in flight or with the drone held.
        var gravity = SIMD3<Float>.zero
        var gravitySamples: Float = 0
        var windowSpeed = 0.0
        var lowestSpeed = Double.infinity
        var slowestEnd = window - 1
        var speeds = Array(repeating: 0.0, count: window)
        for index in 0..<sampleCount {
            if index.isMultiple(of: 1024) { try Task.checkCancellation() }
            let sample = index * 20
            let time = seconds(bytes.insvLE(sample), from: firstStamp)
            if (0...0.5).contains(time) {
                gravity -= vector(sample + 8, scale: accelScale)
                gravitySamples += 1
            }
            let slot = index % window
            let speed = Double(simd_length(vector(sample + 14, scale: gyroScale)))
            windowSpeed += speed - speeds[slot]
            speeds[slot] = speed
            if index >= window - 1, windowSpeed < lowestSpeed {
                lowestSpeed = windowSpeed
                slowestEnd = index
            }
        }
        var bias = SIMD3<Float>.zero
        for index in (slowestEnd - window + 1)...slowestEnd {
            bias += vector(index * 20 + 14, scale: gyroScale)
        }
        bias /= Float(window)
        if simd_length(bias) > 0.02 { bias = .zero }
        gravity /= max(1, gravitySamples)
        var orientation = (0.9...1.1).contains(simd_length(gravity))
            ? simd_quatf(from: simd_normalize(gravity), to: down) : identity
        var smooth = orientation
        var lastTime = -Double.infinity
        var lastRate = SIMD3<Float>.zero
        var poses: [Pose] = []
        poses.reserveCapacity(bytes.count / 20)
        for i in stride(from: 0, to: bytes.count, by: 20) {
            if i.isMultiple(of: 20_480) { try Task.checkCancellation() }
            let time = firstVideoTime + seconds(bytes.insvLE(i), from: origin) - offset
            guard time > lastTime, time >= firstVideoTime - 120, time <= duration + 120 else { continue }
            let step = Float(lastTime.isFinite ? min(time - lastTime, 0.05) : 0)
            let acceleration = vector(i + 8, scale: accelScale)
            var rate = lastRate
            if (0.9...1.1).contains(simd_length(acceleration)) {
                rate += 0.2 * simd_cross(-simd_normalize(acceleration), orientation.inverse.act(down))
            }
            let speed = simd_length(rate)
            if speed > 0, step > 0 {
                orientation = simd_normalize(orientation * simd_quatf(angle: speed * step, axis: rate / speed))
            }
            smooth = simd_slerp(smooth, orientation, 1 - exp(-step / 1.5))
            poses.append(.init(time: time, attitude: orientation, follow: smooth))
            lastTime = time
            lastRate = vector(i + 14, scale: gyroScale) - bias
        }
        guard poses.count > 1 else { return nil }

        var exposures: [Exposure] = []
        if let record = metadata.record(4), record.size % 16 == 0,
           let data = try? record.read(from: metadata.url, limit: 8 << 20) {
            for i in stride(from: 0, to: data.count, by: 16) {
                let time = firstVideoTime + seconds(data.insvLE(i), from: origin)
                let exposure = Double(bitPattern: data.insvLE(i + 8))
                if time >= firstVideoTime - 1e-6, (0...1).contains(exposure),
                   time > (exposures.last?.time ?? -.infinity) {
                    exposures.append(.init(time: time, duration: exposure))
                }
            }
        }
        // The A1 sample documented upstream has an exposure record shorter than the clip.
        let useExposureClock = metadata.info.integer(64) == 2
            && (exposures.first.map { abs($0.time - firstVideoTime) < 1e-6 } ?? false)
            && (exposures.last?.time ?? 0) >= duration - 2 * frameInterval
        return Self(poses: poses, exposures: exposures, useExposureClock: useExposureClock,
                    firstVideoTime: firstVideoTime, frameInterval: frameInterval, mounting: mounting)
    }

    private static func seconds(_ stamp: UInt64, from origin: UInt64) -> Double {
        stamp >= origin ? Double(stamp - origin) / 1e6 : -Double(origin - stamp) / 1e6
    }

    func midExposure(_ pts: Double) -> Double {
        if useExposureClock {
            let frame = ((pts - firstVideoTime) / frameInterval).rounded()
            if frame >= 0, frame < Double(exposures.count) {
                let exposure = exposures[Int(frame)]
                return exposure.time + exposure.duration * 0.5
            }
        }
        let next = Self.firstAfter(exposures, time: pts, at: \.time)
        let nearest = [next - 1, next].filter(exposures.indices.contains).map { exposures[$0] }
            .min { abs($0.time - pts) < abs($1.time - pts) }
        if let nearest, abs(nearest.time - pts) < frameInterval * 0.45 {
            return pts + nearest.duration * 0.5
        }
        return pts
    }

    func rotation(at pts: Double, mode: INSVStabilization) -> simd_quatf {
        guard mode != .off else { return mounting }
        let pose = interpolated(at: midExposure(pts))
        switch mode {
        case .off: return mounting
        case .direction: return mounting * pose.attitude.inverse
        case .follow: return mounting * pose.attitude.inverse * pose.follow
        case .horizon:
            let components = pose.attitude.vector
            let yaw = simd_quatf(angle: 2 * atan2(components.y, components.w), axis: SIMD3(0, 1, 0))
            return mounting * pose.attitude.inverse * yaw
        }
    }

    func interpolated(at time: Double) -> Pose {
        let next = Self.firstAfter(poses, time: time, at: \.time)
        if next == 0 { return poses[0] }
        if next == poses.count { return poses[next - 1] }
        let a = poses[next - 1]
        let b = poses[next]
        let weight = Float((time - a.time) / (b.time - a.time))
        return Pose(time: time, attitude: simd_slerp(a.attitude, b.attitude, weight),
                    follow: simd_slerp(a.follow, b.follow, weight))
    }

    private static func firstAfter<T>(_ samples: [T], time: Double, at keyPath: KeyPath<T, Double>) -> Int {
        var lower = 0
        var upper = samples.count
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if samples[middle][keyPath: keyPath] <= time { lower = middle + 1 } else { upper = middle }
        }
        return lower
    }
}
