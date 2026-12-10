import Foundation

/// Spherical video metadata from an MP4 or MOV file: Spherical Video V2 (`st3d`, `sv3d`) in the
/// video sample entry, or the V1 XMP `uuid` box in the video track. Insta360 Studio, Google's
/// spatial media tools and FFmpeg write these for 360° equirectangular exports.
struct SphericalVideoMetadata: Equatable {
    enum Projection: Equatable {
        /// Horizontal and vertical fractions of the full sphere that the frame covers.
        case equirectangular(horizontal: Float, vertical: Float)
        case cubemap
        case mesh
    }

    var projection: Projection?
    var stereo: VideoStereoLayout?
    /// Yaw, pitch and roll in degrees from `prhd` or the XMP pose tags.
    var pose = SIMD3<Float>(repeating: 0)

    var isEmpty: Bool { projection == nil && stereo == nil }

    /// The player's projection mode for this metadata, or nil when it does not decide one.
    var projectionMode: VideoProjectionMode? {
        guard case let .equirectangular(horizontal, vertical)? = projection else { return nil }
        if horizontal > 0.9, vertical > 0.9 { return .equirect360 }
        if abs(horizontal - 0.5) < 0.1, vertical > 0.9 { return .vr180Equirect }
        return nil
    }

    static func read(url: URL) -> SphericalVideoMetadata? {
        guard url.isFileURL, let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let end = try? handle.seekToEnd() else { return nil }
        var offset: UInt64 = 0
        while offset + 8 <= end {
            guard (try? handle.seek(toOffset: offset)) != nil,
                  let header = try? handle.read(upToCount: 16), header.count >= 8 else { return nil }
            var size = UInt64(header.bigEndianUInt32(at: 0))
            let type = header.fourCC(at: 4)
            var headerSize: UInt64 = 8
            if size == 1 {
                guard header.count >= 16 else { return nil }
                size = header.bigEndianUInt64(at: 8)
                headerSize = 16
            } else if size == 0 {
                size = end - offset
            }
            guard size >= headerSize, offset + size <= end else { return nil }
            if type == "moov" {
                // A moov box is metadata only; refuse anything implausibly large.
                guard size - headerSize < 256 << 20,
                      (try? handle.seek(toOffset: offset + headerSize)) != nil,
                      let moov = try? handle.read(upToCount: Int(size - headerSize)) else { return nil }
                let metadata = parse(moov: moov)
                return metadata.isEmpty ? nil : metadata
            }
            offset += size
        }
        return nil
    }

    /// Parses the contents of a `moov` box (without its header).
    static func parse(moov: Data) -> SphericalVideoMetadata {
        var result = SphericalVideoMetadata()
        for trak in boxes(in: moov) where trak.type == "trak" {
            var track = SphericalVideoMetadata()
            var isVideo = false
            visit(trak.body, into: &track, isVideo: &isVideo)
            if isVideo, !track.isEmpty {
                result = track
                break
            }
        }
        return result
    }

    private static let sphericalXMPUUID = Data([
        0xFF, 0xCC, 0x82, 0x63, 0xF8, 0x55, 0x4A, 0x93, 0x88, 0x14, 0x58, 0x7A, 0x02, 0x52, 0x1F, 0xDD,
    ])
    private static let visualSampleEntries: Set<String> = [
        "hvc1", "hev1", "avc1", "avc3", "dvh1", "dvhe", "av01", "vp09", "apch", "apcn", "apcs", "apco", "ap4h",
    ]

    private static func visit(_ data: Data, into metadata: inout SphericalVideoMetadata, isVideo: inout Bool) {
        for box in boxes(in: data) {
            let body = box.body
            switch box.type {
            case "mdia", "minf", "stbl", "sv3d", "proj":
                visit(body, into: &metadata, isVideo: &isVideo)
            case "hdlr":
                if body.count >= 12, body.fourCC(at: 8) == "vide" { isVideo = true }
            case "stsd":
                if body.count > 8 { visit(body.subdata(8), into: &metadata, isVideo: &isVideo) }
            case let type where visualSampleEntries.contains(type):
                isVideo = true
                if body.count > 78 { visit(body.subdata(78), into: &metadata, isVideo: &isVideo) }
            case "st3d":
                if body.count >= 5 { metadata.stereo = stereo(v2: body[body.startIndex + 4]) }
            case "prhd":
                if body.count >= 16 {
                    metadata.pose = SIMD3(
                        Float(Int32(bitPattern: body.bigEndianUInt32(at: 4))) / 65536,
                        Float(Int32(bitPattern: body.bigEndianUInt32(at: 8))) / 65536,
                        Float(Int32(bitPattern: body.bigEndianUInt32(at: 12))) / 65536)
                }
            case "equi":
                guard body.count >= 20 else { break }
                let scale = Float(UInt64(1) << 32)
                let top = Float(body.bigEndianUInt32(at: 4)) / scale
                let bottom = Float(body.bigEndianUInt32(at: 8)) / scale
                let left = Float(body.bigEndianUInt32(at: 12)) / scale
                let right = Float(body.bigEndianUInt32(at: 16)) / scale
                metadata.projection = .equirectangular(horizontal: 1 - left - right, vertical: 1 - top - bottom)
            case "cbmp":
                metadata.projection = .cubemap
            case "mshp":
                metadata.projection = .mesh
            case "uuid":
                guard body.count > 16, body.prefix(16) == sphericalXMPUUID,
                      let xml = String(data: body.subdata(16), encoding: .utf8) else { break }
                mergeXMP(xml, into: &metadata)
            default:
                break
            }
        }
    }

    /// Fills whatever V2 metadata did not already set from Spherical Video V1 XMP.
    private static func mergeXMP(_ xml: String, into metadata: inout SphericalVideoMetadata) {
        func tag(_ name: String) -> String? {
            guard let open = xml.range(of: "<GSpherical:\(name)>"),
                  let close = xml.range(of: "</GSpherical:\(name)>", range: open.upperBound..<xml.endIndex)
            else { return nil }
            return xml[open.upperBound..<close.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
        }
        func number(_ name: String) -> Float? { tag(name).flatMap(Float.init) }

        if metadata.projection == nil, tag("ProjectionType")?.lowercased() == "equirectangular" {
            var horizontal: Float = 1
            var vertical: Float = 1
            if let width = number("CroppedAreaImageWidthPixels"), let full = number("FullPanoWidthPixels"), full > 0 {
                horizontal = width / full
            }
            if let height = number("CroppedAreaImageHeightPixels"), let full = number("FullPanoHeightPixels"), full > 0 {
                vertical = height / full
            }
            metadata.projection = .equirectangular(horizontal: horizontal, vertical: vertical)
        }
        if metadata.stereo == nil, let mode = tag("StereoMode")?.lowercased() {
            switch mode {
            case "mono": metadata.stereo = .mono
            case "top-bottom": metadata.stereo = .topBottom
            case "left-right": metadata.stereo = .sideBySide
            default: break
            }
        }
        if metadata.pose == .zero {
            metadata.pose = SIMD3(number("InitialViewHeadingDegrees") ?? 0,
                                  number("InitialViewPitchDegrees") ?? 0,
                                  number("InitialViewRollDegrees") ?? 0)
        }
    }

    private static func stereo(v2 mode: UInt8) -> VideoStereoLayout? {
        switch mode {
        case 0: return .mono
        case 1: return .topBottom
        case 2: return .sideBySide
        default: return nil
        }
    }

    private struct Box { var type: String; var body: Data }

    private static func boxes(in data: Data) -> [Box] {
        var result: [Box] = []
        var offset = 0
        while offset + 8 <= data.count {
            var size = Int(data.bigEndianUInt32(at: offset))
            var header = 8
            if size == 1 {
                guard offset + 16 <= data.count else { break }
                let large = data.bigEndianUInt64(at: offset + 8)
                guard large <= UInt64(Int.max) else { break }
                size = Int(large)
                header = 16
            } else if size == 0 {
                size = data.count - offset
            }
            guard size >= header, offset + size <= data.count else { break }
            result.append(Box(type: data.fourCC(at: offset + 4),
                              body: data.subdata(offset + header, offset + size)))
            offset += size
        }
        return result
    }
}

private extension Data {
    func bigEndianUInt32(at offset: Int) -> UInt32 {
        let i = startIndex + offset
        return UInt32(self[i]) << 24 | UInt32(self[i + 1]) << 16 | UInt32(self[i + 2]) << 8 | UInt32(self[i + 3])
    }

    func bigEndianUInt64(at offset: Int) -> UInt64 {
        UInt64(bigEndianUInt32(at: offset)) << 32 | UInt64(bigEndianUInt32(at: offset + 4))
    }

    func fourCC(at offset: Int) -> String {
        let i = startIndex + offset
        return String(decoding: self[i..<i + 4], as: UTF8.self)
    }

    func subdata(_ from: Int, _ to: Int? = nil) -> Data {
        Data(self[(startIndex + from)..<(startIndex + (to ?? count))])
    }
}
