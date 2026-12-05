@preconcurrency import AVFoundation
import Metal
import QuartzCore
import simd

@MainActor
final class INSVPlayback {
    let metadata: INSVMetadata
    let calibration: INSVCalibration
    let decoder: INSVDecoder
    let motion: INSVMotion?
    let duration: CMTime
    let player: AVPlayer
    let hasAudio: Bool
    let frameInterval: Double
    private(set) var isPlaying = false
    private var baseTime = 0.0
    private var hostStart: Double?
    private var audioSeeking = false
    private(set) var seekGeneration = 0
    private var buffering = false
    private var seekTarget: Double?

    var stabilization: INSVStabilization = .off
    var seamOverlay = false
    var availableModes: [INSVStabilization] { motion == nil ? [.off] : INSVStabilization.allCases }
    var time: Double {
        if let seekTarget { return seekTarget }
        if hasAudio {
            let time = player.currentTime().seconds
            return time.isFinite ? min(time, duration.seconds) : baseTime
        }
        let elapsed = hostStart.map { CACurrentMediaTime() - $0 } ?? 0
        return min(baseTime + elapsed, duration.seconds)
    }

    private init(metadata: INSVMetadata, calibration: INSVCalibration, decoder: INSVDecoder,
                 motion: INSVMotion?, duration: CMTime, player: AVPlayer, hasAudio: Bool, frameInterval: Double) {
        self.metadata = metadata
        self.calibration = calibration
        self.decoder = decoder
        self.motion = motion
        self.duration = duration
        self.player = player
        self.hasAudio = hasAudio
        self.frameInterval = frameInterval
        stabilization = motion == nil ? .off : .horizon
    }

    static func asset(for url: URL) -> AVURLAsset {
        AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true,
                                     AVURLAssetOverrideMIMETypeKey: "video/mp4"])
    }

    static func inspect(_ url: URL) async throws -> (INSVMetadata, AVURLAsset, [INSVTrack]) {
        let parse = Task.detached(priority: .userInitiated) { try INSVMetadata.open(url) }
        let metadata = try await parse.value
        let asset = asset(for: url)
        let tracks = try await INSVTrack.load(asset)
        return (metadata, asset, tracks)
    }

    static func open(_ url: URL, device: any MTLDevice) async throws -> INSVPlayback {
        let (metadata, asset, videoTracks) = try await inspect(url)
        guard metadata.isA1 else {
            throw INSVError.invalid("Playback currently supports the Antigravity A1. Detected \(metadata.model)")
        }
        guard metadata.record(0x39) == nil else {
            throw INSVError.invalid("Open the original camera recording. Trimmed INSV timing is unsupported")
        }
        guard let calibration = metadata.calibration else {
            throw INSVError.invalid("No supported two-lens factory calibration was found")
        }
        guard videoTracks.count == 2, metadata.info.integer(79) != 1,
              videoTracks.allSatisfy({ $0.codec == kCMVideoCodecType_HEVC || $0.codec == 0x68657631 }),
              videoTracks.allSatisfy({ $0.size.width == $0.size.height && $0.size.width > 0 }) else {
            throw INSVError.invalid("Expected two square HEVC lens tracks. AVFoundation found \(videoTracks.count) video track(s)")
        }
        if let order = metadata.trackOrder, order > 2 {
            throw INSVError.invalid("Unknown lens track order \(order)")
        }

        let tracks = metadata.trackOrder == 1 ? Array(videoTracks.reversed()) : videoTracks
        let firstVideoTime = max(tracks[0].range.start.seconds, tracks[1].range.start.seconds)
        let duration = CMTimeMinimum(tracks[0].range.end, tracks[1].range.end)
        let fps = tracks[0].fps
        let interval = (1...240).contains(fps) ? 1 / fps : 1 / 30
        guard firstVideoTime.isFinite, duration.seconds.isFinite, duration.seconds > firstVideoTime else {
            throw INSVError.invalid("The lens tracks have no usable time range")
        }
        let task = Task.detached(priority: .userInitiated) {
            try INSVMotion.read(metadata, firstVideoTime: firstVideoTime, frameInterval: interval, duration: duration.seconds)
        }
        let motion: INSVMotion?
        do {
            motion = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: { task.cancel() }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            motion = nil
            print("[INSV] Stabilization unavailable: \(error.localizedDescription)")
        }
        let audio = try await asset.loadTracks(withMediaType: .audio).first
        let player = AVPlayer()
        if let audio {
            let range = CMTimeRangeGetIntersection(try await audio.load(.timeRange),
                                                  otherRange: CMTimeRange(start: .zero, duration: duration))
            if range.duration.seconds > 0 {
                let composition = AVMutableComposition()
                guard let track = composition.addMutableTrack(withMediaType: .audio,
                    preferredTrackID: kCMPersistentTrackID_Invalid) else {
                    throw INSVError.invalid("Unable to create the synchronized audio track")
                }
                try track.insertTimeRange(range, of: audio, at: range.start)
                if range.end < duration {
                    composition.insertEmptyTimeRange(CMTimeRange(start: range.end, end: duration))
                }
                player.replaceCurrentItem(with: AVPlayerItem(asset: composition))
                player.actionAtItemEnd = .pause
            }
        }
        let decoder = try INSVDecoder(asset: asset, tracks: tracks, device: device, interval: interval)
        let source = Self(metadata: metadata, calibration: calibration, decoder: decoder, motion: motion,
                          duration: duration, player: player, hasAudio: player.currentItem != nil,
                          frameInterval: interval)
        source.baseTime = max(0, firstVideoTime)
        return source
    }

    func prepare() async throws {
        let deadline = CACurrentMediaTime() + 15
        while CACurrentMediaTime() < deadline {
            if let failure = decoder.failure { throw INSVError.invalid(failure) }
            if let error = player.currentItem?.error { throw error }
            if decoder.request(time: baseTime) != nil, !hasAudio || player.currentItem?.status == .readyToPlay { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw INSVError.invalid("Timed out waiting for a synchronized lens pair")
    }

    func play() {
        if time >= duration.seconds - 0.001 { seek(to: 0) }
        isPlaying = true
        resumeClockIfReady()
    }

    func pause() {
        baseTime = time
        isPlaying = false
        hostStart = nil
        player.pause()
    }

    func seek(to seconds: Double) {
        let target = min(max(seconds, 0), duration.seconds)
        baseTime = target
        seekTarget = target
        buffering = false
        hostStart = nil
        player.pause()
        seekGeneration += 1
        let generation = seekGeneration
        _ = decoder.request(time: decodeTarget(target), seeking: true)
        guard hasAudio else { return }
        audioSeeking = true
        player.seek(to: CMTime(seconds: target, preferredTimescale: 60_000),
                    toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            Task { @MainActor in
                guard let self, generation == self.seekGeneration else { return }
                self.audioSeeking = false
            }
        }
    }

    func latestFrame() -> INSVFramePair? {
        let target = time
        let pair = decoder.request(time: decodeTarget(target))
        if seekTarget != nil, pair != nil, !audioSeeking {
            seekTarget = nil
            resumeClockIfReady()
        }
        if isPlaying, seekTarget == nil, target >= duration.seconds - 0.001 {
            pause()
        } else if isPlaying, seekTarget == nil, let pair {
            let lag = decodeTarget(target) - pair.time
            if !buffering, lag > max(0.18, 3 * frameInterval), target < duration.seconds - frameInterval {
                baseTime = target
                buffering = true
                hostStart = nil
                player.pause()
            } else if buffering, lag < frameInterval * 1.5 {
                buffering = false
                resumeClockIfReady()
            }
        }
        return pair
    }

    func bodyRotation(for time: Double) -> simd_quatf {
        motion?.rotation(at: time, mode: stabilization) ?? INSVMotion.a1Mounting
    }

    private func decodeTarget(_ time: Double) -> Double {
        // Keep the last displayable frame available when the scrubber is at EOF.
        min(max(0, time), max(0, duration.seconds - frameInterval * 0.5))
    }

    private func resumeClockIfReady() {
        guard isPlaying, seekTarget == nil, !buffering else { return }
        if hasAudio { player.play() } else if hostStart == nil { hostStart = CACurrentMediaTime() }
    }
}
