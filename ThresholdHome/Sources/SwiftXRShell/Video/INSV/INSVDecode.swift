@preconcurrency import AVFoundation
import CoreVideo
import Metal
import os
import VideoToolbox

struct INSVTrack: Sendable {
    let track: AVAssetTrack
    let format: CMVideoFormatDescription
    let range: CMTimeRange
    let fps: Double

    var size: CMVideoDimensions { CMVideoFormatDescriptionGetDimensions(format) }
    var codec: FourCharCode { CMFormatDescriptionGetMediaSubType(format) }

    static func load(_ asset: AVAsset) async throws -> [Self] {
        var result: [Self] = []
        for track in try await asset.loadTracks(withMediaType: .video) {
            guard let format = try await track.load(.formatDescriptions).first else { continue }
            let info = try await track.load(.timeRange, .nominalFrameRate)
            result.append(.init(track: track, format: format, range: info.0, fps: Double(info.1)))
        }
        return result
    }
}

struct INSVColor {
    let range: SIMD4<Float>
    // Kr, Kb, transfer (0 = 709, 1 = sRGB, 2 = HLG, 3 = PQ, 4 = linear), 2020 primaries flag.
    let matrix: SIMD4<Float>

    init(buffer: CVPixelBuffer, format: CMFormatDescription) throws {
        let tenBitScale: Float = 64.0 / 65535
        switch CVPixelBufferGetPixelFormatType(buffer) {
        case kCVPixelFormatType_420YpCbCr8BiPlanarFullRange:
            range = SIMD4(0, 1, 128.0 / 255, 1)
        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange:
            range = SIMD4(16.0 / 255, 255.0 / 219, 128.0 / 255, 255.0 / 224)
        case kCVPixelFormatType_420YpCbCr10BiPlanarFullRange:
            range = SIMD4(0, 65535.0 / 65472, 32768.0 / 65535, 65535.0 / 65472)
        case kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange:
            range = SIMD4(4096.0 / 65535, 65535.0 / 56064, 32768.0 / 65535, 65535.0 / 57344)
        default: throw INSVError.invalid("VideoToolbox returned an unsupported YUV format")
        }
        func value(_ attachment: CFString, _ ext: CFString) -> String? {
            (CVBufferCopyAttachment(buffer, attachment, nil) as? String)
                ?? (CMFormatDescriptionGetExtension(format, extensionKey: ext) as? String)
        }
        let coefficients = value(kCVImageBufferYCbCrMatrixKey, kCMFormatDescriptionExtension_YCbCrMatrix)
        let is2020 = coefficients == kCVImageBufferYCbCrMatrix_ITU_R_2020 as String
        let is601 = coefficients == kCVImageBufferYCbCrMatrix_ITU_R_601_4 as String
        let primaries = value(kCVImageBufferColorPrimariesKey, kCMFormatDescriptionExtension_ColorPrimaries)
        let transfer = value(kCVImageBufferTransferFunctionKey, kCMFormatDescriptionExtension_TransferFunction)
        let mode: Float
        if transfer == (kCVImageBufferTransferFunction_sRGB as String) { mode = 1 }
        else if transfer == (kCVImageBufferTransferFunction_ITU_R_2100_HLG as String) { mode = 2 }
        else if transfer == (kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String) { mode = 3 }
        else if transfer == (kCVImageBufferTransferFunction_Linear as String) { mode = 4 }
        else { mode = 0 }
        matrix = SIMD4(is2020 ? 0.2627 : (is601 ? 0.299 : 0.2126),
                       is2020 ? 0.0593 : (is601 ? 0.114 : 0.0722),
                       mode, primaries == kCVImageBufferColorPrimaries_ITU_R_2020 as String ? 1 : 0)
    }
}

struct INSVTexture {
    let buffer: CVPixelBuffer
    let luma: CVMetalTexture
    let chroma: CVMetalTexture
    let y: any MTLTexture
    let uv: any MTLTexture
    let color: INSVColor

    init(buffer: CVPixelBuffer, format: CMFormatDescription, cache: CVMetalTextureCache) throws {
        guard CVPixelBufferGetIOSurface(buffer) != nil, CVPixelBufferGetPlaneCount(buffer) == 2 else {
            throw INSVError.invalid("Expected IOSurface-backed bi-planar video")
        }
        let tenBit = CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
            || CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
        func plane(_ index: Int, _ pixelFormat: MTLPixelFormat) throws -> (CVMetalTexture, any MTLTexture) {
            var image: CVMetalTexture?
            let status = CVMetalTextureCacheCreateTextureFromImage(nil, cache, buffer, nil, pixelFormat,
                CVPixelBufferGetWidthOfPlane(buffer, index), CVPixelBufferGetHeightOfPlane(buffer, index), index, &image)
            guard status == kCVReturnSuccess, let image, let texture = CVMetalTextureGetTexture(image) else {
                throw VideoSourceError.textureCreationFailed(status)
            }
            return (image, texture)
        }
        self.buffer = buffer
        self.color = try INSVColor(buffer: buffer, format: format)
        (luma, y) = try plane(0, tenBit ? .r16Unorm : .r8Unorm)
        (chroma, uv) = try plane(1, tenBit ? .rg16Unorm : .rg8Unorm)
    }
}

// The immutable pair is shared between the decoder queue and renderer. Pixel buffers
// and their texture views are read-only until the last GPU command using them completes.
struct INSVFramePair: @unchecked Sendable {
    let front: INSVTexture
    let back: INSVTexture
    let time: Double
    let skew: Double
}

private final class INSVTrackReader {
    struct Frame: @unchecked Sendable {
        let buffer: CVPixelBuffer
        let time: Double
    }

    let track: INSVTrack
    let reader: AVAssetReader
    let output: AVAssetReaderTrackOutput
    let session: VTDecompressionSession
    let hardware: Bool
    private let decoderFormat: CMVideoFormatDescription
    private let result = OSAllocatedUnfairLock(initialState: (status: OSStatus(noErr), frame: Optional<Frame>.none))
    private var started = false
    private(set) var decoded = 0
    private(set) var decoderDrops = 0
    private(set) var decodeSeconds: Double = 0

    init(asset: AVAsset, track: INSVTrack, startingAt time: Double) throws {
        self.track = track
        reader = try AVAssetReader(asset: asset)
        output = AVAssetReaderTrackOutput(track: track.track, outputSettings: nil)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw INSVError.invalid("AVFoundation cannot demux track \(track.track.trackID)") }
        reader.add(output)
        let start = Self.keyframe(for: track, time: time)
        reader.timeRange = CMTimeRange(start: start, duration: .positiveInfinity)
        let format = Self.repairedHEVC(track.format)
        decoderFormat = format
        let atoms = CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms)
            as? [String: Data]
        let config = atoms?["hvcC"]
        let tenBit = config.map { $0.count > 17 && ($0[17] & 7 >= 2 || $0[1] & 31 == 2) } ?? false
        let full = CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_FullRangeVideo) as? Bool ?? false
        let pixelFormat = tenBit
            ? (full ? kCVPixelFormatType_420YpCbCr10BiPlanarFullRange : kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange)
            : (full ? kCVPixelFormatType_420YpCbCr8BiPlanarFullRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        let attributes = [
            kCVPixelBufferPixelFormatTypeKey as String: pixelFormat,
            kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()
        ] as CFDictionary
        let specification = [kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder as String: true] as CFDictionary
        var decoder: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(allocator: nil, formatDescription: format,
            decoderSpecification: specification, imageBufferAttributes: attributes,
            outputCallback: nil, decompressionSessionOut: &decoder)
        guard status == noErr, let decoder else {
            throw INSVError.invalid("Hardware HEVC decoder unavailable for track \(track.track.trackID) (\(status))")
        }
        session = decoder
        var value: Unmanaged<CFTypeRef>?
        VTSessionCopyProperty(decoder, key: kVTDecompressionPropertyKey_UsingHardwareAcceleratedVideoDecoder,
                              allocator: nil, valueOut: &value)
        hardware = value?.takeRetainedValue() as? Bool ?? true
        guard reader.startReading() else { throw reader.error ?? INSVError.invalid("Unable to start AVFoundation reader") }
    }

    deinit {
        reader.cancelReading()
        VTDecompressionSessionInvalidate(session)
    }

    func next() throws -> Frame? {
        while let sample = output.copyNextSampleBuffer() {
            guard CMSampleBufferGetNumSamples(sample) > 0, CMSampleBufferGetDataBuffer(sample) != nil else { continue }
            // Readers can begin at a non-sync sample around an edit point. Feed only
            // from the first random-access sample after the chosen seek start.
            if !started {
                let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[String: Any]]
                if attachments?.first?[kCMSampleAttachmentKey_NotSync as String] as? Bool == true { continue }
                started = true
            }
            let compressed = try sampleForDecoder(sample)
            let result = self.result
            result.withLock { $0 = (noErr, nil) }
            var flags = VTDecodeInfoFlags()
            let began = ProcessInfo.processInfo.systemUptime
            let status = VTDecompressionSessionDecodeFrame(session, sampleBuffer: compressed, flags: [], infoFlagsOut: &flags) {
                decodeStatus, _, image, timestamp, _ in
                let frame = image.flatMap { timestamp.seconds.isFinite ? Frame(buffer: $0, time: timestamp.seconds) : nil }
                result.withLock { $0 = (decodeStatus, frame) }
            }
            let (callbackStatus, frame) = result.withLock { value in
                let output = value
                value = (noErr, nil)
                return output
            }
            decodeSeconds += ProcessInfo.processInfo.systemUptime - began
            guard status == noErr, callbackStatus == noErr else {
                throw INSVError.invalid("Track \(track.track.trackID) decode failed (\(status), \(callbackStatus))")
            }
            if let frame { decoded += 1; return frame }
            decoderDrops += 1
        }
        if let error = reader.error { throw error }
        return nil
    }

    private func sampleForDecoder(_ sample: CMSampleBuffer) throws -> CMSampleBuffer {
        if CMSampleBufferGetFormatDescription(sample).map({ CFEqual($0, decoderFormat) }) == true { return sample }
        guard CMSampleBufferGetNumSamples(sample) == 1, let block = CMSampleBufferGetDataBuffer(sample) else {
            throw INSVError.invalid("Unsupported compressed sample layout (\(CMSampleBufferGetNumSamples(sample)) samples)")
        }
        var timing = CMSampleTimingInfo(duration: sample.duration, presentationTimeStamp: sample.presentationTimeStamp,
                                        decodeTimeStamp: sample.decodeTimeStamp)
        var size = CMSampleBufferGetSampleSize(sample, at: 0)
        var rebuilt: CMSampleBuffer?
        let status = CMSampleBufferCreateReady(allocator: nil, dataBuffer: block, formatDescription: decoderFormat,
            sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &rebuilt)
        guard status == noErr, let rebuilt else { throw INSVError.invalid("Could not update compressed HEVC format (\(status))") }
        if let source = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false),
           let destination = CMSampleBufferGetSampleAttachmentsArray(rebuilt, createIfNecessary: true),
           let original = CFArrayGetValueAtIndex(source, 0), let target = CFArrayGetValueAtIndex(destination, 0) {
            let originalDictionary = Unmanaged<CFDictionary>.fromOpaque(original).takeUnretainedValue()
            let targetDictionary = Unmanaged<CFMutableDictionary>.fromOpaque(target).takeUnretainedValue()
            CFDictionaryApplyFunction(originalDictionary, { key, value, context in
                guard let context else { return }
                let dictionary = Unmanaged<CFMutableDictionary>.fromOpaque(context).takeUnretainedValue()
                CFDictionarySetValue(dictionary, key, value)
            }, Unmanaged.passUnretained(targetDictionary).toOpaque())
        }
        return rebuilt
    }

    private static func keyframe(for track: INSVTrack, time: Double) -> CMTime {
        guard time > track.range.start.seconds,
              let cursor = track.track.makeSampleCursor(presentationTimeStamp: CMTime(seconds: time, preferredTimescale: 60_000))
        else { return .zero }
        while !cursor.currentSampleSyncInfo.sampleIsFullSync.boolValue || cursor.presentationTimeStamp.seconds > time {
            guard cursor.stepInDecodeOrder(byCount: -1) != 0 else { return .zero }
        }
        return CMTimeMaximum(.zero, cursor.presentationTimeStamp)
    }

    // A1 firmware observed by GyroView leaves general_profile_tier_level blank in hvcC.
    // Keep the original format extensions and restore its profile fields from the SPS.
    static func repairedHEVC(_ original: CMFormatDescription) -> CMFormatDescription {
        guard var extensions = CMFormatDescriptionGetExtensions(original) as? [String: Any],
              var atoms = extensions[kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms as String] as? [String: Data],
              let config = atoms["hvcC"], let repaired = INSVHEVC.repairConfiguration(config) else { return original }
        atoms["hvcC"] = repaired
        extensions[kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms as String] = atoms
        let size = CMVideoFormatDescriptionGetDimensions(original)
        var format: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreate(allocator: nil, codecType: CMFormatDescriptionGetMediaSubType(original),
            width: size.width, height: size.height, extensions: extensions as CFDictionary, formatDescriptionOut: &format)
        return format ?? original
    }
}

enum INSVHEVC {
    static func repairConfiguration(_ config: Data) -> Data? {
        guard config.count >= 23, config[1] & 31 == 0 else { return nil }
        var cursor = 23
        for _ in 0..<Int(config[22]) {
            guard config.count - cursor >= 3 else { return nil }
            let isSPS = config[cursor] & 63 == 33
            let count = Int(config[cursor + 1]) * 256 + Int(config[cursor + 2])
            cursor += 3
            for _ in 0..<count {
                guard config.count - cursor >= 2 else { return nil }
                let length = Int(config[cursor]) * 256 + Int(config[cursor + 1])
                cursor += 2
                guard config.count - cursor >= length else { return nil }
                if isSPS {
                    var rbsp: [UInt8] = []
                    var zeros = 0
                    for byte in config[cursor..<(cursor + length)] {
                        if zeros >= 2, byte == 3 { zeros = 0; continue }
                        rbsp.append(byte)
                        zeros = byte == 0 ? zeros + 1 : 0
                        if rbsp.count == 15 { break }
                    }
                    guard rbsp.count == 15, rbsp[3] & 31 != 0 else { return nil }
                    var repaired = config
                    repaired.replaceSubrange(1..<13, with: rbsp[3..<15])
                    return repaired
                }
                cursor += length
            }
        }
        return nil
    }
}

final class INSVDecoder: @unchecked Sendable {
    private struct Request: Equatable {
        var generation = 0
        var time = 0.0
    }
    private struct State {
        var request = Request()
        var busy = false
        var pair: INSVFramePair?
        var error: String?
        var eos = false
        var stats = ""
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let queue = DispatchQueue(label: "threshold.insv.decode", qos: .userInitiated)
    private let asset: AVAsset
    private let tracks: [INSVTrack]
    private let cache: CVMetalTextureCache
    private let tolerance: Double
    private let interval: Double
    // Access below is confined to the decode queue.
    private var readers: [INSVTrackReader] = []
    private var pending: [INSVTrackReader.Frame?] = [nil, nil]
    private var generation = -1
    private var dropped = 0
    private var pairs = 0
    private var reportTime = 0.0

    init(asset: AVAsset, tracks: [INSVTrack], device: any MTLDevice, interval: Double) throws {
        self.asset = asset
        self.tracks = tracks
        self.interval = interval
        tolerance = min(interval * 0.45, 0.012)
        var cache: CVMetalTextureCache?
        let status = CVMetalTextureCacheCreate(nil, nil, device, nil, &cache)
        guard status == kCVReturnSuccess, let cache else { throw VideoSourceError.textureCacheCreationFailed(status) }
        self.cache = cache
    }

    var failure: String? { state.withLock { $0.error } }
    var diagnostics: String { state.withLock { $0.stats } }

    func request(time: Double, seeking: Bool = false) -> INSVFramePair? {
        let (launch, pair) = state.withLock { state -> (Bool, INSVFramePair?) in
            if seeking {
                state.request.generation += 1
                state.pair = nil
                state.eos = false
                state.error = nil
            }
            state.request.time = time
            let needsFrame = state.pair.map { time - $0.time >= interval * 0.9 } ?? true
            let launch = !state.busy && !state.eos && state.error == nil && needsFrame
            if launch { state.busy = true }
            return (launch, state.pair)
        }
        if launch { queue.async { [weak self] in self?.work() } }
        return pair
    }

    private func work() {
        let request = state.withLock { $0.request }
        defer { state.withLock { $0.busy = false } }
        do {
            if generation != request.generation {
                // Release the previous hardware sessions before opening replacements.
                readers.removeAll()
                pending = [nil, nil]
                CVMetalTextureCacheFlush(cache, 0)
                readers = try tracks.map { try INSVTrackReader(asset: asset, track: $0, startingAt: request.time) }
                generation = request.generation
                reportTime = 0
                pairs = 0
                dropped = 0
            }
            var candidate: (INSVTrackReader.Frame, INSVTrackReader.Frame)?
            var eos = false
            // Bound each catch-up burst and abandon obsolete work promptly on a seek.
            for _ in 0..<64 {
                if state.withLock({ $0.request.generation != request.generation }) { return }
                for lens in 0..<2 where pending[lens] == nil { pending[lens] = try readers[lens].next() }
                guard let front = pending[0], let back = pending[1] else { eos = true; break }
                let skew = front.time - back.time
                if abs(skew) > tolerance {
                    pending[skew < 0 ? 0 : 1] = nil
                    dropped += 1
                    continue
                }
                let time = max(front.time, back.time)
                if time > request.time + interval * 0.10, !eos {
                    // On initial open or paused seek, the first decodable frame can
                    // start a fraction of a frame after the requested position.
                    if candidate == nil, state.withLock({ $0.pair == nil }), time <= request.time + interval {
                        candidate = (front, back)
                        pending = [nil, nil]
                    }
                    break
                }
                if let previous = candidate {
                    if time < max(previous.0.time, previous.1.time) {
                        pending = [nil, nil]
                        dropped += 2
                        continue
                    }
                    dropped += 2
                }
                candidate = (front, back)
                pending = [nil, nil]
            }
            let pair: INSVFramePair?
            if let (front, back) = candidate {
                pair = try INSVFramePair(front: INSVTexture(buffer: front.buffer, format: readers[0].track.format, cache: cache),
                                         back: INSVTexture(buffer: back.buffer, format: readers[1].track.format, cache: cache),
                                         time: max(front.time, back.time), skew: front.time - back.time)
                pairs += 1
            } else {
                pair = nil
            }
            let reachedEnd = eos
            let reportNow = ProcessInfo.processInfo.systemUptime
            let hasNewReport = reportTime == 0 || eos || reportNow - reportTime >= 2
            if hasNewReport { reportTime = reportNow }
            let report = hasNewReport ? readers.map { reader in
                let rate = Double(reader.decoded) / max(reader.decodeSeconds, 0.001)
                return String(format: "track %d HW=%@ decoded=%d drops=%d decode fps=%.1f",
                    reader.track.track.trackID, reader.hardware ? "yes" : "no", reader.decoded, reader.decoderDrops, rate)
            }.joined(separator: ", ") : ""
            state.withLock { state in
                guard state.request.generation == request.generation else { return }
                if let pair, pair.time >= (state.pair?.time ?? -.infinity) { state.pair = pair }
                if hasNewReport {
                    state.stats = "\(report), pairs=\(pairs) dropped lenses=\(dropped) IOSurface plane views=\(4 * pairs) skew ms=\((state.pair?.skew ?? 0) * 1000)"
                }
                state.eos = reachedEnd
                if reachedEnd && state.pair == nil { state.error = "No synchronized lens frames could be decoded at this position" }
            }
            if hasNewReport, INSVPerformance.enabled {
                print("[insv] \(diagnostics)")
            }
        } catch {
            state.withLock {
                if $0.request.generation == request.generation { $0.error = error.localizedDescription }
            }
        }
    }
}
