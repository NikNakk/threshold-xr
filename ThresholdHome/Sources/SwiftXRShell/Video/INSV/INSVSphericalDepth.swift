import Foundation
import simd

/// Cube directions use the same right/up/backward convention as the desktop renderer.
/// Each perspective crop overfills its nominal face for cross-view alignment.
struct INSVDepthView: Sendable {
    let viewToSphere: simd_float3x3
    let fov: SIMD4<Float>

    static func cube(aspect: Float) -> [Self] {
        let tangent = tan(50 * Float.pi / 180)
        let h = tangent * max(aspect, 1)
        let v = tangent / min(aspect, 1)
        let up = SIMD3<Float>(0, 1, 0)
        return [
            (SIMD3<Float>(0, 0, -1), up), (SIMD3<Float>(1, 0, 0), up),
            (SIMD3<Float>(0, 0, 1), up), (SIMD3<Float>(-1, 0, 0), up),
            (up, SIMD3<Float>(0, 0, 1)), (-up, SIMD3<Float>(0, 0, -1)),
        ].map { forward, guide in
            let right = simd_cross(forward, guide)
            let correctedUp = simd_cross(right, forward)
            return Self(viewToSphere: .init(columns: (right, correctedUp, -forward)), fov: SIMD4(-h, h, -v, v))
        }
    }

    static func direction(u: Float, v: Float) -> SIMD3<Float> {
        let longitude = (u - 0.5) * (2 * Float.pi)
        let latitude = (0.5 - v) * Float.pi
        let horizontal = cos(latitude)
        return SIMD3(sin(longitude) * horizontal, sin(latitude), -cos(longitude) * horizontal)
    }

    func projection(of ray: SIMD3<Float>) -> (uv: SIMD2<Float>, cosAngle: Float, weight: Float)? {
        let cosine = -simd_dot(viewToSphere.columns.2, ray)
        guard cosine > 0 else { return nil }
        let x = simd_dot(viewToSphere.columns.0, ray) / (cosine * fov.y)
        let y = simd_dot(viewToSphere.columns.1, ray) / (cosine * fov.w)
        let border = 1 - max(abs(x), abs(y))
        guard border > 0 else { return nil }
        let blend = min(1, border / 0.35)
        return (SIMD2(0.5 + x * 0.5, 0.5 - y * 0.5), cosine, cosine * blend * blend * (3 - 2 * blend))
    }
}

struct INSVPerspectiveDepth: Sendable {
    let view: INSVDepthView
    let width: Int
    let height: Int
    let values: [Float]
    private let lower: Float
    private let inverseSpread: Float

    init(view: INSVDepthView, width: Int, height: Int, values: [Float]) {
        self.view = view
        self.width = width
        self.height = height
        self.values = values
        let samples = stride(from: 0, to: values.count, by: max(1, values.count / 1024))
            .map { values[$0] }.filter(\.isFinite).sorted()
        lower = samples.isEmpty ? 0 : samples[samples.count * 5 / 100]
        let upper = samples.isEmpty ? 0 : samples[samples.count * 95 / 100]
        inverseSpread = upper - lower > 1e-5 ? 1 / (upper - lower) : 0
    }

    func sample(_ ray: SIMD3<Float>) -> (value: Float, cosine: Float, weight: Float)? {
        guard inverseSpread > 0, let hit = view.projection(of: ray) else { return nil }
        let pixel = hit.uv * SIMD2(Float(width), Float(height)) - 0.5
        let x = min(max(pixel.x, 0), Float(width - 1))
        let y = min(max(pixel.y, 0), Float(height - 1))
        let x0 = Int(x), x1 = min(x0 + 1, width - 1)
        let y0 = Int(y), y1 = min(y0 + 1, height - 1)
        let dx = x - Float(x0), dy = y - Float(y0)
        let top = values[y0 * width + x0] * (1 - dx) + values[y0 * width + x1] * dx
        let bottom = values[y1 * width + x0] * (1 - dx) + values[y1 * width + x1] * dx
        let depth = top * (1 - dy) + bottom * dy
        guard depth.isFinite else { return nil }
        return (min(max((depth - lower) * inverseSpread, -1), 2), hit.cosAngle, hit.weight)
    }
}

struct INSVSphericalDepth: Sendable {
    let width: Int
    let height: Int
    let values: [Float]
    let confidence: [UInt8]
    let overlapRMSBefore: Double
    let overlapRMSAfter: Double

    var coverage: Double { Double(confidence.count { $0 > 0 }) / Double(confidence.count) }

    static func stitch(_ views: [INSVPerspectiveDepth], width: Int, height: Int) throws -> Self {
        guard views.count == 6, width > 0, height > 0 else {
            throw INSVError.invalid("Spherical depth needs six perspective predictions and a positive atlas size")
        }
        let (parameters, before, after) = align(views)
        var values = [Float](repeating: 0, count: width * height)
        var confidence = [UInt8](repeating: 0, count: values.count)
        for y in 0..<height {
            if y.isMultiple(of: 16) { try Task.checkCancellation() }
            let v = (Float(y) + 0.5) / Float(height)
            for x in 0..<width {
                let ray = INSVDepthView.direction(u: (Float(x) + 0.5) / Float(width), v: v)
                var sum: Float = 0, square: Float = 0, weight: Float = 0, strongest: Float = 0
                for (index, view) in views.enumerated() {
                    guard let sample = view.sample(ray) else { continue }
                    // A perspective estimate describes axial depth. Convert aligned
                    // inverse axial depth to inverse distance along the spherical ray.
                    let value = sample.cosine * (Float(parameters[index * 2]) * sample.value + Float(parameters[index * 2 + 1]))
                    sum += value * sample.weight
                    square += value * value * sample.weight
                    weight += sample.weight
                    strongest = max(strongest, sample.weight)
                }
                guard weight > 0 else { continue }
                let i = y * width + x
                let mean = sum / weight
                let disagreement = sqrt(max(0, square / weight - mean * mean))
                let agreement = max(0.05, 1 - 3 * disagreement)
                let support = min(1, 0.56 + 0.9 * (1 - strongest / weight))
                values[i] = mean
                confidence[i] = UInt8((255 * agreement * support).rounded())
            }
        }
        let validSamples = stride(from: 0, to: values.count, by: max(1, values.count / 4096))
            .filter { confidence[$0] != 0 }.map { values[$0] }.sorted()
        if !validSamples.isEmpty {
            let low = validSamples[validSamples.count / 100]
            let high = validSamples[validSamples.count * 99 / 100]
            if high - low > 1e-5 {
                for i in values.indices where confidence[i] != 0 {
                    values[i] = min(max((values[i] - low) / (high - low), 0), 1)
                }
            } else {
                values = [Float](repeating: 0, count: values.count)
                confidence = [UInt8](repeating: 0, count: values.count)
            }
        }
        return Self(width: width, height: height, values: values, confidence: confidence,
                    overlapRMSBefore: before, overlapRMSAfter: after)
    }

    private struct Overlap {
        let a: Int, b: Int
        let valueA: Double, valueB: Double
        let cosineA: Double, cosineB: Double
        let weight: Double

        func residual(_ parameters: [Double]) -> Double {
            valueA * parameters[a] + cosineA * parameters[a + 1] -
                valueB * parameters[b] - cosineB * parameters[b + 1]
        }
    }

    /// Global affine fit over shared rays, with a soft identity prior to keep weakly
    /// observed directions bounded and one anchored view to fix the relative scale.
    private static func align(_ views: [INSVPerspectiveDepth]) -> ([Double], Double, Double) {
        var overlaps: [Overlap] = []
        for y in 0..<32 {
            let v = (Float(y) + 0.5) / 32
            let area = Double(sin(v * .pi))
            for x in 0..<64 {
                let ray = INSVDepthView.direction(u: (Float(x) + 0.5) / 64, v: v)
                let samples = views.map { $0.sample(ray) }
                for i in samples.indices {
                    guard let a = samples[i], a.weight >= 0.075 else { continue }
                    for j in (i + 1)..<samples.count {
                        guard let b = samples[j], b.weight >= 0.075 else { continue }
                        overlaps.append(Overlap(a: 2 * i, b: 2 * j,
                            valueA: Double(a.value * a.cosine), valueB: Double(b.value * b.cosine),
                            cosineA: Double(a.cosine), cosineB: Double(b.cosine),
                            weight: area * Double(a.weight * b.weight)))
                    }
                }
            }
        }
        let base = views.flatMap { _ in [1.0, 0.0] }
        guard !overlaps.isEmpty else { return (base, 0, 0) }
        let n = base.count
        let weights = overlaps.reduce(0) { $0 + $1.weight }
        var parameters = base
        for iteration in 0..<3 {
            var system = [Double](repeating: 0, count: n * n)
            var rhs = [Double](repeating: 0, count: n)
            for index in 0..<n {
                let prior = weights * (index < 2 ? 2 : 0.025)
                system[index * n + index] = prior
                rhs[index] = prior * base[index]
            }
            for match in overlaps {
                let terms = [(match.a, match.valueA), (match.a + 1, match.cosineA),
                             (match.b, -match.valueB), (match.b + 1, -match.cosineB)]
                let magnitude = abs(match.residual(parameters))
                let weight = match.weight * (iteration == 0 ? 1 : min(1, 0.12 / max(1e-6, magnitude)))
                for (row, coefficient) in terms {
                    for (column, value) in terms { system[row * n + column] += weight * coefficient * value }
                }
            }
            // Solve the positive definite normal equations. The diagonal prior
            // keeps unconstrained views and flat predictions well conditioned.
            for k in 0..<n {
                let pivot = system[k * n + k]
                for row in (k + 1)..<n {
                    let factor = system[row * n + k] / pivot
                    for column in (k + 1)..<n { system[row * n + column] -= factor * system[k * n + column] }
                    rhs[row] -= factor * rhs[k]
                }
            }
            for row in (0..<n).reversed() {
                var value = rhs[row]
                for column in (row + 1)..<n { value -= system[row * n + column] * parameters[column] }
                parameters[row] = value / system[row * n + row]
            }
        }
        for i in parameters.indices {
            parameters[i] = i.isMultiple(of: 2) ? min(4, max(0.15, parameters[i])) : min(2, max(-2, parameters[i]))
        }
        func rms(_ values: [Double]) -> Double {
            sqrt(overlaps.reduce(0) { total, match in
                let residual = match.residual(values)
                return total + match.weight * residual * residual
            } / weights)
        }
        return (parameters, rms(base), rms(parameters))
    }

    func littleEndianFloat16() -> Data {
        values.map { Float16($0).bitPattern.littleEndian }.withUnsafeBytes { Data($0) }
    }
}
