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
        var count = 0
        var total = 0.0
        var max = 0.0
    }

    private let gpu = OSAllocatedUnfairLock(initialState: GPU())
    private var window = CACurrentMediaTime()
    private var previousCPU = 0.0
    private var previousDisplayTime: Int64?
    private var frames = 0
    private var skipped = 0
    private var total = 0.0
    private var longest = 0.0

    func track(_ buffer: any MTLCommandBuffer) {
        guard Self.enabled else { return }
        let gpu = self.gpu
        buffer.addCompletedHandler { finished in
            let value = finished.gpuEndTime - finished.gpuStartTime
            guard finished.status == .completed, value > 0 else { return }
            gpu.withLock {
                $0.count += 1
                $0.total += value
                $0.max = max($0.max, value)
            }
        }
    }

    func record(startedAt: Double, frame: XRFrame, decoder: INSVDecoder) {
        guard Self.enabled else { return }
        let now = CACurrentMediaTime()
        let elapsed = now - window
        let duration = now - startedAt
        frames += 1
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
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        func seconds(_ time: timeval) -> Double { Double(time.tv_sec) + Double(time.tv_usec) / 1e6 }
        let cpu = seconds(usage.ru_utime) + seconds(usage.ru_stime)
        print(String(format: "[INSV XR] %.1f fps frame+wait avg/max %.2f/%.2f ms, GPU avg/max %.2f/%.2f ms, skipped prediction periods=%d, CPU %.1f%%, peak RSS %.1f MiB, thermal=%d",
            Double(frames) / elapsed, total * 1000 / Double(frames), longest * 1000,
            gpuSample.total * 1000 / Double(max(1, gpuSample.count)), gpuSample.max * 1000,
            skipped, previousCPU > 0 ? 100 * (cpu - previousCPU) / elapsed : 0,
            Double(usage.ru_maxrss) / 1_048_576, ProcessInfo.processInfo.thermalState.rawValue))
        print("[INSV XR] \(decoder.diagnostics)")
        previousCPU = cpu
        window = now
        frames = 0
        skipped = 0
        total = 0
        longest = 0
    }
}
