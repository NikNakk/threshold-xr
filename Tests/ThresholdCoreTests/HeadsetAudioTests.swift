import CoreAudio
import CThresholdAudio
import Foundation
import Testing
@testable import ThresholdCore

@Suite("Headset audio")
struct HeadsetAudioTests {
    @Test func parsesCommands() throws {
        #expect(try HeadsetAudioCommand.parse(["mute"]) == .mute)
        #expect(try HeadsetAudioCommand.parse(["volume", "35"]) == .volume(0.35))
        for bad in [[], ["mute", "now"], ["volume"], ["volume", "101"], ["volume", "-1"], ["volume", "loud"], ["toggle"]] {
            #expect(throws: HeadsetAudioCommand.UsageError()) { try HeadsetAudioCommand.parse(bad) }
        }
    }

    @Test func savedMuteIsNotReportedAsSilent() {
        var state = HeadsetAudioState()
        #expect(HeadsetAudioCommand.mute.failure(in: HeadsetAudioReport(state)) != nil)

        state.devices = [device("headset", "PS VR2", nativeMute: true)]
        state.selectedUID = "headset"
        state.level.muted = true
        // Another output is current: the mute is saved for later, as asked.
        #expect(HeadsetAudioCommand.mute.failure(in: HeadsetAudioReport(state)) == nil)
        #expect(!HeadsetAudioReport(state).silent)

        state.defaultOutputUID = "headset"
        #expect(HeadsetAudioCommand.mute.failure(in: HeadsetAudioReport(state)) != nil)
        state.managingOutput = true
        #expect(HeadsetAudioReport(state).silent)
        #expect(HeadsetAudioCommand.mute.failure(in: HeadsetAudioReport(state)) == nil)

        // Without a hardware mute, silence needs the running tap.
        state.devices = [device("headset", "PS VR2")]
        #expect(!HeadsetAudioReport(state).silent)
        state.tapStatus = .running
        #expect(HeadsetAudioReport(state).silent)
    }

    @Test func socketCarriesCommandsAndReplacesAStaleFile() throws {
        let directory = URL(filePath: "/tmp/txr-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = HeadsetAudioSocket.url(in: directory)
        #expect(throws: (any Error).self) { try HeadsetAudioCommand.status.run(directory: directory) }
        try Data("stale".utf8).write(to: url)

        let server = try HeadsetAudioServer(url: url) { command in
            var report = HeadsetAudioReport(HeadsetAudioState())
            if case .volume(let volume) = command { report.volume = volume }
            return report
        }
        #expect(try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int == 0o600)
        #expect(try HeadsetAudioCommand.volume(0.25).run(directory: directory).volume == 0.25)

        // A client that sends nonsense does not stop the next one.
        let fd = try HeadsetAudioSocket.open(url) { connect($0, $1, $2) }
        #expect(HeadsetAudioSocket.write(Data("nonsense".utf8), to: fd))
        #expect(HeadsetAudioSocket.read(from: fd) == nil)
        close(fd)
        #expect(try HeadsetAudioCommand.volume(0.5).run(directory: directory).volume == 0.5)

        server.stop()
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test func runningControllerAnswersUntilShutdown() throws {
        let directory = URL(filePath: "/tmp/txr-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: directory) }
        let controller = HeadsetAudioController(directory: directory) { _ in }
        controller.start()
        #expect(!controller.perform(.status).managing)  // Waits for start on the audio queue.
        #expect(try !HeadsetAudioCommand.status.run(directory: directory).managing)

        // A second instance does not own the output, and must leave the first one's socket alone.
        let second = HeadsetAudioController(directory: directory) { _ in }
        second.start()
        #expect(second.perform(.status).error != nil)
        second.shutdown()
        #expect(try HeadsetAudioCommand.status.run(directory: directory).error == nil)

        controller.shutdown()
        #expect(throws: (any Error).self) { try HeadsetAudioCommand.status.run(directory: directory) }
    }

    @Test func identifiesOnlyAnUnambiguousHeadset() {
        let display = device("display", "DisplayPort")
        let psvr = device("headset", "PlayStation VR 2")
        #expect(HeadsetAudioDevice.suggestedUID(in: [display, psvr]) == "headset")
        #expect(HeadsetAudioDevice.suggestedUID(in: [display]) == nil)
        #expect(HeadsetAudioDevice.suggestedUID(in: [psvr, device("other", "PS VR2")]) == nil)
        #expect(HeadsetAudioDevice.suggestedUID(in: [display, device("oculus", "Rift S")]) == "oculus")
    }

    @Test func mediaKeysOnlyHandleMissingControlsOnTheManagedDefault() {
        let uid = "headset"
        var state = HeadsetAudioState()
        state.devices = [device(uid, "PS VR2", nativeMute: true)]
        state.selectedUID = uid
        state.defaultOutputUID = uid
        #expect(!state.handlesMediaKey(.volumeUp))

        state.managingOutput = true
        #expect(state.handlesMediaKey(.volumeUp))
        #expect(state.handlesMediaKey(.volumeDown))
        #expect(!state.handlesMediaKey(.mute))

        state.devices = [device(uid, "PS VR2", nativeVolume: true)]
        #expect(!state.handlesMediaKey(.volumeUp))
        #expect(state.handlesMediaKey(.mute))

        state.defaultOutputUID = "speakers"
        #expect(!state.handlesMediaKey(.mute))
        state.defaultOutputUID = uid
        state.devices = []
        #expect(!state.handlesMediaKey(.mute))
    }

    @Test func heldVolumeKeysApplyRelativeStepsAndMutePreservesTheLevel() {
        var level = HeadsetAudioLevel(volume: 0.5)
        for _ in 0..<2 { HeadsetAudioMediaKey.volumeDown.apply(to: &level) }
        #expect(level.volume == 0.375)
        HeadsetAudioMediaKey.mute.apply(to: &level)
        #expect(level == HeadsetAudioLevel(volume: 0.375, muted: true))
        HeadsetAudioMediaKey.mute.apply(to: &level)
        for _ in 0..<16 { HeadsetAudioMediaKey.volumeUp.apply(to: &level) }
        #expect(level == HeadsetAudioLevel(volume: 1))
        for _ in 0..<17 { HeadsetAudioMediaKey.volumeDown.apply(to: &level) }
        #expect(level.volume == 0)
    }

    private func device(_ uid: String, _ name: String, nativeVolume: Bool = false,
                        nativeMute: Bool = false) -> HeadsetAudioDevice {
        .init(uid: uid, name: name, manufacturer: "", transport: "DisplayPort",
              sampleRate: 48_000, outputChannels: 2, inputChannels: 0, outputStreams: 1,
              streamFormats: [], bufferFrames: nil, nativeVolume: nativeVolume, nativeMute: nativeMute,
              canBeDefault: true, softwareAvailable: true)
    }

    @Test func recoveryRespectsAnExternalRouteChange() {
        let route = HeadsetAudioRoute(previous: "speaker", headset: "headset")
        #expect(route.recovery(current: "headset", available: ["speaker", "headset"], ownsDisconnect: false) == .restore)
        #expect(route.recovery(current: "headset", available: ["headset"], ownsDisconnect: false) == .deferUntilAvailable)
        #expect(route.recovery(current: "other", available: ["speaker", "headset", "other"], ownsDisconnect: false) == .relinquish)
        #expect(route.recovery(current: "other", available: ["speaker", "other"], ownsDisconnect: true) == .restore)
        #expect(route.recovery(current: "other", available: ["speaker", "other"], ownsDisconnect: false) == .relinquish)
        #expect(route.recovery(current: nil, available: [], ownsDisconnect: false) == .deferUntilAvailable)
    }

    @Test func usesImmersiveSessionFlagsForAutomaticRouting() async throws {
        let home = try TemporaryDirectory()
        let connected = MonadoClientInfo(id: 1, name: "browser", flags: [])
        let immersive = MonadoClientInfo(id: 1, name: "browser", flags: [.sessionActive])
        let browserOnly = try await monadoStatus(in: home, running: true, connections: 1, clients: [connected])
        let webXR = try await monadoStatus(in: home, running: true, connections: 1, clients: [immersive])
        let ended = try await monadoStatus(in: home, running: true)
        #expect(browserOnly.immersiveAudioSessionActive == false)
        #expect(webXR.immersiveAudioSessionActive == true)
        #expect(ended.immersiveAudioSessionActive == false)
    }

    @Test func rendersGainMuteAndPlanarChannels() throws {
        let dsp = try #require(ThresholdAudioDSPCreate(2, 0.5))
        defer { ThresholdAudioDSPDestroy(dsp) }
        var input: [Float] = [1, -1, 0.5, -0.5]
        var left: [Float] = [0, 0]
        var right: [Float] = [0, 0]
        let planar = AudioBufferList.allocate(maximumBuffers: 2)
        defer { free(planar.unsafeMutablePointer) }
        planar.unsafeMutablePointer.pointee.mNumberBuffers = 2
        var time = AudioTimeStamp()
        time.mFlags = .sampleTimeValid
        func render(leftFrames: Int = 2) {
            // The HAL zeros the output buffers before each callback.
            left = [0, 0]
            right = [0, 0]
            input.withUnsafeMutableBytes { inputBuffer in
                var interleaved = AudioBufferList(mNumberBuffers: 1, mBuffers: .init(
                    mNumberChannels: 2, mDataByteSize: UInt32(inputBuffer.count), mData: inputBuffer.baseAddress
                ))
                left.withUnsafeMutableBytes { leftBuffer in
                    right.withUnsafeMutableBytes { rightBuffer in
                        planar[0] = .init(mNumberChannels: 1, mDataByteSize: UInt32(leftFrames * 4), mData: leftBuffer.baseAddress)
                        planar[1] = .init(mNumberChannels: 1, mDataByteSize: UInt32(rightBuffer.count), mData: rightBuffer.baseAddress)
                        withUnsafePointer(to: time) { timestamp in
                            _ = ThresholdAudioRender(0, timestamp, &interleaved, timestamp, planar.unsafeMutablePointer,
                                                     timestamp, UnsafeMutableRawPointer(dsp))
                        }
                    }
                }
            }
        }
        render()
        #expect(left == [0.5, 0.25])
        #expect(right == [-0.5, -0.25])
        ThresholdAudioDSPSetGain(dsp, 0)
        time.mSampleTime = 10
        render()
        #expect(left == [0, 0])
        #expect(right == [0, 0])
        ThresholdAudioDSPSetGain(dsp, 1)
        time.mSampleTime = 12
        render()
        #expect(left == [0.5, 0.5])
        #expect(right == [-0.5, -0.5])
        render(leftFrames: 1)
        #expect(left == [0, 0])
        let metrics = ThresholdAudioDSPGetMetrics(dsp)
        #expect(metrics.callbacks == 4)
        #expect(metrics.discontinuities == 1)
        #expect(metrics.underruns == 1)
    }
}
