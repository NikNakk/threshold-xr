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

/// Per-frame timeline of video mode for finding dropped frames, written as CSV to the path in
/// `THRESHOLD_FRAME_TRACE`. All times are CACurrentMediaTime seconds; GPU times arrive later
/// from completion handlers and are written as their own rows keyed by frame index.
///   frame,entry,beforeXR,encodeStart,encodeEnd,exit,displayTimeNs,periodNs,playing,depth
///   gpu,frame,start,end
@MainActor
final class FrameTrace {
    static let shared: FrameTrace? = ProcessInfo.processInfo.environment["THRESHOLD_FRAME_TRACE"].flatMap { FrameTrace(path: $0) }
    private let handle: FileHandle
    private let lock = OSAllocatedUnfairLock(initialState: [String]())
    private var index = 0
    var entry = 0.0, beforeXR = 0.0, encodeStart = 0.0, encodeEnd = 0.0

    private init?(path: String) {
        guard FileManager.default.createFile(atPath: path, contents: nil),
              let handle = FileHandle(forWritingAtPath: path) else { return nil }
        self.handle = handle
        print("[trace] writing frame timeline to \(path)")
    }

    func gpu(_ buffer: any MTLCommandBuffer) {
        let frame = index, lock = self.lock
        buffer.addCompletedHandler { b in
            lock.withLock { $0.append(String(format: "gpu,%d,%.6f,%.6f", frame, b.gpuStartTime, b.gpuEndTime)) }
        }
    }

    func finish(frame: XRFrame, playing: Bool, depth: Bool) {
        let exit = CACurrentMediaTime()
        var rows = lock.withLock { rows in defer { rows.removeAll() }; return rows }
        rows.append(String(format: "frame,%d,%.6f,%.6f,%.6f,%.6f,%.6f,%lld,%lld,%d,%d", index, entry, beforeXR, encodeStart, encodeEnd,
                           exit, frame.predictedDisplayTime, frame.predictedDisplayPeriod, playing ? 1 : 0, depth ? 1 : 0))
        handle.write((rows.joined(separator: "\n") + "\n").data(using: .utf8)!)
        index += 1
        encodeStart = 0; encodeEnd = 0
    }
}
