// Container and calibration conventions adapted from GyroView (Copyright 2026 Bubo², MIT).
// See docs/third-party/GyroView-MIT.txt and docs/insv-playback.md.
import Foundation
import simd

enum INSVError: LocalizedError {
    case invalid(String)
    var errorDescription: String? {
        switch self {
        case let .invalid(reason): return "INSV: \(reason)"
        }
    }
}

struct INSVRecord: Sendable {
    let id: UInt8
    let format: UInt8
    let offset: UInt64
    let size: Int

    func read(from url: URL, limit: Int) throws -> Data {
        guard size <= limit else { throw INSVError.invalid("Record \(id) exceeds the supported size") }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        return try file.insvRead(at: offset, count: size)
    }
}

extension FileHandle {
    fileprivate func insvRead(at offset: UInt64, count: Int) throws -> Data {
        try seek(toOffset: offset)
        guard count > 0 else { return Data() }
        guard let bytes = try read(upToCount: count), bytes.count == count else {
            throw INSVError.invalid("Unexpected end of file")
        }
        return bytes
    }
}

extension Data {
    func insvLE<T: FixedWidthInteger>(_ offset: Int, as: T.Type = T.self) -> T {
        withUnsafeBytes { T(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: T.self)) }
    }
}

struct INSVMetadata: Sendable {
    let url: URL
    let trailerStart: UInt64
    let records: [INSVRecord]
    let info: INSVProto

    var model: String { info.string(2) ?? "Unknown camera" }
    var isA1: Bool { model.caseInsensitiveCompare("Antigravity A1") == .orderedSame }
    var trackOrder: UInt64? { info.integer(80) }
    // A1 recordings carry legacy v1 (tag 5), polynomial v2 (53/55) and Mei v3 (54/56)
    // strings. A marker scene transplanted into an A1 recording showed that Insta360
    // Studio projects with v3: its intrinsics match Studio to 0.16 px at 1920 wide.
    // v2 with the shared 96° focal convention is the closest polynomial model. Both
    // are opt-in until the headset test; legacy v1 stays the default.
    /// Which of the camera's lens calibrations to project with. Insta360 Studio uses the v3 Mei
    /// model (tags 54 and 56), so it is the default; the others remain for comparison through
    /// `THRESHOLD_INSV_CALIBRATION=legacy|polynomial`. Each falls back to the next model present.
    enum CalibrationChoice: String { case legacy, polynomial, mei }
    static let calibrationChoice = ProcessInfo.processInfo.environment["THRESHOLD_INSV_CALIBRATION"]
        .flatMap(CalibrationChoice.init(rawValue:)) ?? .mei

    var calibration: INSVCalibration? {
        let tags: [Int]
        switch Self.calibrationChoice {
        case .legacy: tags = [5, 111, 54, 53, 17, 112, 56, 55]
        case .polynomial: tags = [53, 55, 5, 111, 17, 112]
        case .mei: tags = [54, 56, 53, 55, 5, 111, 17, 112]
        }
        for tag in tags {
            if let text = info.string(tag), let calibration = INSVCalibration(text) { return calibration }
        }
        return nil
    }

    static func open(_ url: URL) throws -> Self {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let end = try file.seekToEnd()
        guard end >= 78 else { throw INSVError.invalid("Recording is truncated") }
        let tail = try file.insvRead(at: end - 78, count: 78)
        guard tail.suffix(32).elementsEqual("8db42d694ccc418790edff439fe026bf".utf8) else {
            throw INSVError.invalid("Camera metadata trailer is missing. Open the original recording or its main companion file")
        }
        let size = UInt64(tail.insvLE(38, as: UInt32.self))
        guard size >= 78, size <= end, tail.insvLE(42, as: UInt32.self) == 3 else {
            throw INSVError.invalid("Unsupported or damaged trailer footer")
        }
        let start = end - size
        let lastHeader = end - 78
        let lastSize = UInt64(tail.insvLE(2, as: UInt32.self))
        guard lastSize <= lastHeader - start else { throw INSVError.invalid("Invalid trailer record size") }

        var records: [INSVRecord] = []
        if tail[1] == 0 {
            let indexStart = lastHeader - lastSize
            guard lastSize > 0, lastSize <= 2560, lastSize % 10 == 0 else {
                throw INSVError.invalid("Invalid trailer index")
            }
            let index = try file.insvRead(at: indexStart, count: Int(lastSize))
            for slot in stride(from: 0, to: index.count, by: 10) {
                let length = Int(index.insvLE(slot + 2, as: UInt32.self))
                let relative = UInt64(index.insvLE(slot + 6, as: UInt32.self))
                guard length > 0, index[slot] != 0 else { continue }
                guard relative <= indexStart - start, UInt64(length) <= indexStart - start - relative else {
                    throw INSVError.invalid("Trailer index points outside the payload")
                }
                records.append(.init(id: index[slot], format: index[slot + 1], offset: start + relative, size: length))
            }
        } else {
            var cursor = end - 72
            while cursor > start {
                guard cursor - start >= 6, records.count < 256 else {
                    throw INSVError.invalid("Invalid contiguous trailer")
                }
                let header = try file.insvRead(at: cursor - 6, count: 6)
                let length = Int(header.insvLE(2, as: UInt32.self))
                guard UInt64(length) <= cursor - start - 6 else { throw INSVError.invalid("Truncated trailer record") }
                cursor -= 6 + UInt64(length)
                records.append(.init(id: header[1], format: header[0], offset: cursor, size: length))
            }
        }
        guard records.filter({ $0.id == 1 }).count == 1, let info = records.first(where: { $0.id == 1 && $0.format == 1 }) else {
            throw INSVError.invalid("Camera information record is missing or ambiguous")
        }
        return try Self(url: url, trailerStart: start, records: records,
                        info: INSVProto(info.read(from: url, limit: 1 << 20)))
    }

    func record(_ id: UInt8) -> INSVRecord? { records.first { $0.id == id } }

    func containerReport() throws -> [String] {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let end = try file.seekToEnd()
        var offset: UInt64 = 0
        var boxes: [String] = []
        while offset <= trailerStart, end - offset >= 8, boxes.count < 64 {
            let header = try file.insvRead(at: offset, count: 8)
            let type = String(decoding: header[4..<8], as: UTF8.self)
            let size32 = UInt64(header.insvLE(0, as: UInt32.self).byteSwapped)
            var size = size32 == 0 ? end - offset : size32
            var headerSize: UInt64 = 8
            if size32 == 1 {
                guard end - offset >= 16 else { break }
                let extended = try file.insvRead(at: offset + 8, count: 8)
                size = extended.insvLE(0, as: UInt64.self).byteSwapped
                headerSize = 16
            }
            guard size >= headerSize, size <= end - offset else { break }
            boxes.append("Box \(type) offset=\(offset) bytes=\(size)")
            offset += size
            if offset == trailerStart { break }
        }
        return boxes
    }

    var report: String {
        let names: [UInt8: String] = [1: "info", 3: "IMU", 4: "exposure", 6: "frame times", 7: "GPS"]
        let inventory = records.sorted { $0.id < $1.id }.map { record in
            "\(String(format: "0x%02x", record.id)) \(names[record.id] ?? "payload") format=\(record.format) offset=\(record.offset) bytes=\(record.size)"
        }
        let lenses = calibration?.lenses.enumerated().map { index, lens in
            "Lens \(index) centre=\(lens.centre) focal=\(lens.focal) orientation=\(lens.bodyToLens.vector) radial=\(lens.radial) distortion=\(lens.distortion) translation=\(lens.translation)"
        } ?? []
        return ([
            "\(model), firmware \(info.string(3) ?? "unknown"), capture mode \(info.string(22) ?? "unknown")",
            "Trailer starts at \(trailerStart), layout=\(info.integer(79) ?? 0), track order=\(trackOrder ?? 0), calibration=v\(calibration?.version ?? 0)",
            "PTS source=\(info.integer(64) ?? 0), readout ms=\(info.double(25) ?? 0), IMU offset ms=\(info.double(28) ?? 0)"
        ] + lenses + inventory).joined(separator: "\n")
    }
}

struct INSVProto: Sendable {
    enum Value: Sendable { case integer(UInt64), fixed64(UInt64), bytes(Data) }
    let fields: [Int: Value]

    init(_ data: Data) throws {
        var cursor = 0
        var result: [Int: Value] = [:]
        func varint() throws -> UInt64 {
            var value: UInt64 = 0
            for shift in stride(from: 0, through: 63, by: 7) {
                guard cursor < data.count else { break }
                let byte = data[cursor]
                cursor += 1
                if shift == 63 && byte > 1 { break }
                value |= UInt64(byte & 0x7f) << shift
                if byte < 128 { return value }
            }
            throw INSVError.invalid("Malformed protobuf varint")
        }
        func advance(_ size: UInt64) throws -> Range<Int> {
            guard size <= data.count - cursor else { throw INSVError.invalid("Truncated protobuf field") }
            let start = cursor
            cursor += Int(size)
            return start..<cursor
        }
        while cursor < data.count {
            let key = try varint()
            let tag = Int(key >> 3)
            guard tag > 0, tag < 1 << 29 else { throw INSVError.invalid("Invalid protobuf tag") }
            switch key & 7 {
            case 0: result[tag] = .integer(try varint())
            case 1: result[tag] = .fixed64(data.insvLE(try advance(8).lowerBound))
            case 2: result[tag] = .bytes(data.subdata(in: try advance(varint())))
            case 5: _ = try advance(4)
            default: throw INSVError.invalid("Unsupported protobuf wire type")
            }
        }
        fields = result
    }

    func integer(_ tag: Int) -> UInt64? { if case let .integer(value) = fields[tag] { return value }; return nil }
    func double(_ tag: Int) -> Double? { if case let .fixed64(value) = fields[tag] { return Double(bitPattern: value) }; return nil }
    func bytes(_ tag: Int) -> Data? { if case let .bytes(value) = fields[tag] { return value }; return nil }
    func string(_ tag: Int) -> String? { bytes(tag).flatMap { String(data: $0, encoding: .utf8) } }
    func message(_ tag: Int) -> Self? { bytes(tag).flatMap { try? Self($0) } }
}

struct INSVLens: Sendable {
    // Normalised in the individual lens frame. The body and lens axes are right, down, forward.
    let bodyToLens: simd_quatf
    let centre: SIMD2<Float>
    let focal: SIMD2<Float>
    let radial: SIMD4<Float>
    // x = k5, yz = Brown tangential coefficients, w = Mei xi. A negative xi selects angle polynomial.
    let distortion: SIMD4<Float>
    let translation: SIMD3<Float>

    static func rotation(index: Int, yaw: Float, pitch: Float, roll: Float) -> simd_quatf {
        let radians = Float.pi / 180
        let quarterTurn = floor(roll / 90 + 0.5) * 90
        return simd_quatf(angle: (2 * quarterTurn - roll) * radians, axis: SIMD3(0, 0, 1))
            * simd_quatf(angle: Float(index) * .pi + pitch * radians, axis: SIMD3(1, 0, 0))
            * simd_quatf(angle: yaw * radians, axis: SIMD3(0, 1, 0))
    }

    // v3 angles follow a different convention, recovered from Studio's rendering of a
    // transplanted marker scene (lens-to-lens rotation within 0.04°). The last factor
    // maps its body axes onto the right/down/forward body frame used here.
    static func meiRotation(index: Int, yaw: Float, pitch: Float, roll: Float) -> simd_quatf {
        let radians = Float.pi / 180
        let toBody = simd_quatf(simd_float3x3(rows: [SIMD3(-1, 0, 0), SIMD3(0, 0, -1), SIMD3(0, -1, 0)]))
        return simd_quatf(angle: pitch * radians, axis: SIMD3(0, 1, 0))
            * simd_quatf(angle: yaw * radians, axis: SIMD3(1, 0, 0))
            * simd_quatf(angle: -roll * radians, axis: SIMD3(0, 0, 1))
            * simd_quatf(angle: Float(index) * .pi, axis: SIMD3(1, 0, 0))
            * toBody
    }
}

struct INSVCalibration: Sendable {
    let version: Int
    let lenses: [INSVLens]

    init?(_ string: String) {
        let tokens = string.split(separator: "_", omittingEmptySubsequences: false)
        let numbers = tokens.compactMap { Float($0) }
        guard numbers.count == tokens.count, numbers.allSatisfy(\.isFinite), numbers.first == 2 else { return nil }
        let count: Int
        switch numbers.count {
        case 16: version = 1; count = 6
        case 34: version = 2; count = 16
        case 40: version = 3; count = 19
        case 56: version = 6; count = 27
        default: return nil
        }
        guard let word = UInt32(exactly: numbers[numbers.count - 1]), version == 1 || word >> 16 == version else { return nil }
        var result: [INSVLens] = []
        for index in 0..<2 {
            let b = Array(numbers[(1 + index * count)..<(1 + (index + 1) * count)])
            let mei = version == 3 || version == 6
            let dimensions = version == 6 ? 24 : (mei ? 16 : 13)
            let width = version == 1 ? numbers[13] : b[dimensions]
            let height = version == 1 ? numbers[14] : b[dimensions + 1]
            guard height > 0, abs(width / height - 2) < 0.02, b[0] > 0 else { return nil }
            let centreIndex = mei ? 3 : 1
            let centre = SIMD2(b[centreIndex] / height - Float(index), b[centreIndex + 1] / height)
            guard (0...1).contains(centre.x), (0...1).contains(centre.y) else { return nil }
            let a = centreIndex + 2
            var focal = SIMD2<Float>(repeating: 1)
            var radial = SIMD4<Float>(repeating: 0)
            var distortion = SIMD4<Float>(0, 0, 0, -1)
            if mei {
                focal = SIMD2(b[1], b[2]) / height
                guard focal.x > 0, focal.y > 0 else { return nil }
                radial = SIMD4(b[11], b[12], b[13], version == 6 ? b[14] : 0)
                distortion = version == 6 ? SIMD4(b[15], b[16], b[17], b[0]) : SIMD4(0, b[14], b[15], b[0])
            } else if version == 1 {
                radial.x = b[0] / (height * (96 * .pi / 180))
            } else {
                // The first field is the same image radius as in v1, which spans 96°
                // under an equidistant model. Its focal length in pixels per radian
                // scales the angle polynomial directly. Normalising the polynomial to
                // that radius at 100° instead shortened the focal length by 2.7%.
                let c = SIMD4(b[9], b[10], b[11], b[12])
                guard c.x > 0 else { return nil }
                radial = c * (b[0] / (height * (96 * .pi / 180)))
            }
            let translation = version == 1 ? SIMD3<Float>.zero : SIMD3(b[a + 3], b[a + 4], b[a + 5])
            let rotation = version == 3
                ? INSVLens.meiRotation(index: index, yaw: b[a], pitch: b[a + 1], roll: b[a + 2])
                : INSVLens.rotation(index: index, yaw: b[a], pitch: b[a + 1], roll: b[a + 2])
            result.append(INSVLens(bodyToLens: rotation,
                                   centre: centre, focal: focal, radial: radial, distortion: distortion, translation: translation))
        }
        lenses = result
    }
}
