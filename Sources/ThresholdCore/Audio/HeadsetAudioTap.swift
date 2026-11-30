import CoreAudio
import CThresholdAudio
import Foundation

public struct HeadsetAudioTapMetrics: Equatable, Sendable {
    public let callbacks: UInt64
    public let underruns: UInt64
    public let discontinuities: UInt64
    /// Difference between the HAL input and output host timestamps, in milliseconds.
    public let estimatedLatencyMS: Double?
}

protocol HeadsetAudioProcessing: AnyObject {
    var metrics: HeadsetAudioTapMetrics? { get }
    func setGain(_ gain: Float)
}

@available(macOS 14.2, *)
final class HeadsetAudioTap: HeadsetAudioProcessing {
    private var tap: AudioObjectID = 0
    private var aggregate: AudioDeviceID = 0
    private var ioProc: AudioDeviceIOProcID?
    private var dsp: OpaquePointer?

    init(endpoint: HeadsetHAL.Endpoint, gain: Float) throws {
        guard endpoint.info.softwareAvailable else {
            throw HeadsetAudioError.unavailable("Software control requires a single-stream, output-only PCM device.")
        }
        do { try start(endpoint: endpoint, gain: gain) }
        catch {
            stop()
            throw error
        }
    }

    deinit { stop() }

    func setGain(_ gain: Float) {
        if let dsp { ThresholdAudioDSPSetGain(dsp, gain) }
    }

    var metrics: HeadsetAudioTapMetrics? {
        guard let dsp else { return nil }
        let counters = ThresholdAudioDSPGetMetrics(dsp)
        return HeadsetAudioTapMetrics(
            callbacks: counters.callbacks, underruns: counters.underruns, discontinuities: counters.discontinuities,
            estimatedLatencyMS: counters.latencyNanoseconds > 0 ? Double(counters.latencyNanoseconds) / 1_000_000 : nil
        )
    }

    private func start(endpoint: HeadsetHAL.Endpoint, gain: Float) throws {
        var pid = getpid()
        var process = AudioObjectID(0)
        var size = UInt32(MemoryLayout.size(ofValue: process))
        var translate = HeadsetHAL.address(kAudioHardwarePropertyTranslatePIDToProcessObject)
        try HeadsetHAL.check(
            AudioObjectGetPropertyData(HeadsetHAL.system, &translate, UInt32(MemoryLayout.size(ofValue: pid)), &pid, &size, &process),
            "Looking up Threshold XR’s Core Audio process"
        )
        guard process != 0 else {
            throw HeadsetAudioError.unavailable("Threshold XR could not exclude its playback from the audio tap.")
        }

        let description = CATapDescription(excludingProcesses: [process], deviceUID: endpoint.info.uid, stream: 0)
        description.name = "Threshold XR Headset Audio"
        description.isPrivate = true
        description.muteBehavior = .mutedWhenTapped
        try HeadsetHAL.check(AudioHardwareCreateProcessTap(description, &tap), "Creating the headset output tap")
        guard let tapUID = HeadsetHAL.string(tap, kAudioTapPropertyUID),
              let tapFormat = HeadsetHAL.format(tap, kAudioTapPropertyFormat),
              HeadsetHAL.isFloatPCM(tapFormat),
              tapFormat.mChannelsPerFrame == endpoint.info.outputChannels else {
            throw HeadsetAudioError.unavailable("The headset tap returned an incompatible channel layout or sample format.")
        }

        let config: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Threshold XR Headset Audio",
            kAudioAggregateDeviceUIDKey: "com.thresholdxr.audio.\(UUID().uuidString)",
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceMainSubDeviceKey: endpoint.info.uid,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: endpoint.info.uid]],
            kAudioAggregateDeviceTapAutoStartKey: false,
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: tapUID, kAudioSubTapDriftCompensationKey: true]],
        ]
        try HeadsetHAL.check(AudioHardwareCreateAggregateDevice(config as CFDictionary, &aggregate),
                             "Creating the headset audio aggregate")

        // The HAL can publish the aggregate before its stream list is ready.
        // Bounded wait on the control queue, never on the UI or IO thread.
        for _ in 0..<40 {
            if aggregateReady(for: tapFormat) { break }
            Thread.sleep(forTimeInterval: 0.025)
        }
        guard aggregateReady(for: tapFormat) else {
            throw HeadsetAudioError.unavailable("Core Audio did not expose a matching tap input and headset output.")
        }
        guard let dsp = ThresholdAudioDSPCreate(tapFormat.mChannelsPerFrame, gain) else {
            throw HeadsetAudioError.unavailable("Could not allocate headset audio processing state.")
        }
        self.dsp = dsp
        try HeadsetHAL.check(
            AudioDeviceCreateIOProcID(aggregate, ThresholdAudioRender, UnsafeMutableRawPointer(dsp), &ioProc),
            "Registering headset audio processing"
        )
        try HeadsetHAL.check(AudioDeviceStart(aggregate, ioProc),
                             "Starting headset audio processing. Check System Audio Recording permission")
    }

    private func aggregateReady(for tapFormat: AudioStreamBasicDescription) -> Bool {
        guard HeadsetHAL.property(aggregate, HeadsetHAL.address(kAudioDevicePropertyDeviceIsAlive), UInt32(0)) == 1,
              HeadsetHAL.channels(aggregate, HeadsetHAL.input) == Int(tapFormat.mChannelsPerFrame),
              HeadsetHAL.channels(aggregate, HeadsetHAL.output) == Int(tapFormat.mChannelsPerFrame) else { return false }
        return [HeadsetHAL.input, HeadsetHAL.output].allSatisfy { scope in
            guard let streams = HeadsetHAL.ids(aggregate, HeadsetHAL.address(kAudioDevicePropertyStreams, scope)),
                  streams.count == 1,
                  let format = HeadsetHAL.format(streams[0], kAudioStreamPropertyVirtualFormat) else { return false }
            return HeadsetHAL.isFloatPCM(format) && format.mSampleRate == tapFormat.mSampleRate
                && format.mChannelsPerFrame == tapFormat.mChannelsPerFrame
        }
    }

    private func stop() {
        var canFreeDSP = true
        if let ioProc {
            AudioDeviceStop(aggregate, ioProc)
            canFreeDSP = AudioDeviceDestroyIOProcID(aggregate, ioProc) == noErr
            self.ioProc = nil
        }
        if aggregate != 0 {
            AudioHardwareDestroyAggregateDevice(aggregate)
            aggregate = 0
        }
        if tap != 0 {
            AudioHardwareDestroyProcessTap(tap)
            tap = 0
        }
        // If a failing HAL cannot unregister the callback, retain its small
        // context for the life of the process rather than risk use-after-free.
        if let dsp, canFreeDSP { ThresholdAudioDSPDestroy(dsp) }
        dsp = nil
    }
}
