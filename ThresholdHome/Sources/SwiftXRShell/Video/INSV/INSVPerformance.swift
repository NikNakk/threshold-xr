import Darwin
import Foundation
import Metal
import os
import QuartzCore
import SwiftXR

@MainActor
final class INSVPerformance {
    nonisolated static let enabled = ProcessInfo.processInfo.environment["THRESHOLD_INSV_DIAGNOSTICS"] == "1"
    private struct GPU {
        var samples: [Double] = []
    }

    private let gpu = OSAllocatedUnfairLock(initialState: GPU())
    private var window = CACurrentMediaTime()
    private var previousCPU = 0.0
    private var previousDisplayTime: Int64?
    private var frames = 0
    private var depthFrames = 0
    private var skipped = 0
    private var total = 0.0
    private var longest = 0.0

    func track(_ buffer: any MTLCommandBuffer) {
        guard Self.enabled else { return }
        let gpu = self.gpu
        buffer.addCompletedHandler { finished in
            let value = finished.gpuEndTime - finished.gpuStartTime
            guard finished.status == .completed, value > 0 else { return }
            gpu.withLock { $0.samples.append(value) }
        }
    }

    func record(startedAt: Double, frame: XRFrame, decoder: INSVDecoder, usedDepth: Bool) {
        guard Self.enabled else { return }
        let now = CACurrentMediaTime()
        let elapsed = now - window
        let duration = now - startedAt
        frames += 1
        if usedDepth { depthFrames += 1 }
        total += duration
        longest = max(duration, longest)
        if let previousDisplayTime, frame.predictedDisplayPeriod > 0 {
            let delta = Double(frame.predictedDisplayTime - previousDisplayTime) / Double(frame.predictedDisplayPeriod)
            if delta > 1.5 { skipped += max(0, Int(delta.rounded()) - 1) }
        }
        previousDisplayTime = frame.predictedDisplayTime
        guard elapsed >= 2 else { return }

        let gpuSample = gpu.withLock { value in
            let current = value
            value = GPU()
            return current
        }
        let samples = gpuSample.samples.sorted()
        let p95 = samples.isEmpty ? 0 : samples[Int(ceil(0.95 * Double(samples.count))) - 1]
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        func seconds(_ time: timeval) -> Double { Double(time.tv_sec) + Double(time.tv_usec) / 1e6 }
        let cpu = seconds(usage.ru_utime) + seconds(usage.ru_stime)
        print(String(format: "[INSV XR] %.1f fps frame+wait avg/max %.2f/%.2f ms, GPU avg/p95/max %.2f/%.2f/%.2f ms, depth frames=%d/%d, skipped prediction periods=%d, CPU %.1f%%, peak RSS %.1f MiB, thermal=%d",
            Double(frames) / elapsed, total * 1000 / Double(frames), longest * 1000,
            samples.reduce(0, +) * 1000 / Double(max(1, samples.count)), p95 * 1000, (samples.last ?? 0) * 1000,
            depthFrames, frames, skipped, previousCPU > 0 ? 100 * (cpu - previousCPU) / elapsed : 0,
            Double(usage.ru_maxrss) / 1_048_576, ProcessInfo.processInfo.thermalState.rawValue))
        print("[INSV XR] \(decoder.diagnostics)")
        previousCPU = cpu
        window = now
        frames = 0
        depthFrames = 0
        skipped = 0
        total = 0
        longest = 0
    }
}
