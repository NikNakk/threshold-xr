import Foundation

/// Valve's KeyValues: the text form (`.acf`, `.vdf`) and the binary form of
/// macOS Steam's app info cache (`appcache/appinfo.vdf`).
public indirect enum KeyValue: Sendable, Equatable {
    case string(String)
    case object([String: KeyValue])

    public subscript(key: String) -> KeyValue? {
        guard case let .object(values) = self else { return nil }
        // Keys are case-insensitive in Valve's files.
        return values[key] ?? values.first { $0.key.caseInsensitiveCompare(key) == .orderedSame }?.value
    }

    public var string: String? {
        if case let .string(value) = self { return value }
        return nil
    }

    public var children: [String: KeyValue] {
        if case let .object(values) = self { return values }
        return [:]
    }
}

public enum KeyValueError: Error, Equatable {
    case unexpectedEnd
    case unexpectedToken(String)
    case unsupportedAppInfo(UInt32)
    case malformedAppInfo
    case unsupportedPackageInfo(UInt32)
}

public enum KeyValues {
    /// Parses text KeyValues: quoted or bare tokens, `{ }` blocks and `//` comments.
    public static func parse(_ text: String) throws -> KeyValue {
        var tokens = Tokenizer(Array(text.unicodeScalars))
        var root: [String: KeyValue] = [:]
        while let key = try tokens.next() {
            guard case let .word(name) = key else { throw KeyValueError.unexpectedToken("}") }
            root[name] = try value(&tokens)
        }
        return .object(root)
    }

    private enum Token: Equatable { case word(String), open, close }

    private static func value(_ tokens: inout Tokenizer) throws -> KeyValue {
        guard let token = try tokens.next() else { throw KeyValueError.unexpectedEnd }
        switch token {
        case let .word(value): return .string(value)
        case .close: throw KeyValueError.unexpectedToken("}")
        case .open:
            var values: [String: KeyValue] = [:]
            while true {
                guard let next = try tokens.next() else { throw KeyValueError.unexpectedEnd }
                switch next {
                case .close: return .object(values)
                case .open: throw KeyValueError.unexpectedToken("{")
                case let .word(key): values[key] = try value(&tokens)
                }
            }
        }
    }

    private struct Tokenizer {
        let scalars: [Unicode.Scalar]
        var index = 0
        init(_ scalars: [Unicode.Scalar]) { self.scalars = scalars }

        mutating func next() throws -> Token? {
            while index < scalars.count {
                let c = scalars[index]
                if CharacterSet.whitespacesAndNewlines.contains(c) { index += 1; continue }
                if c == "/", index + 1 < scalars.count, scalars[index + 1] == "/" {
                    while index < scalars.count, scalars[index] != "\n" { index += 1 }
                    continue
                }
                // Conditionals such as [$WIN32] are ignored.
                if c == "[" {
                    while index < scalars.count, scalars[index] != "]" { index += 1 }
                    index += 1
                    continue
                }
                if c == "{" { index += 1; return .open }
                if c == "}" { index += 1; return .close }
                if c == "\"" {
                    index += 1
                    var out = String.UnicodeScalarView()
                    while index < scalars.count, scalars[index] != "\"" {
                        if scalars[index] == "\\", index + 1 < scalars.count {
                            index += 1
                            switch scalars[index] {
                            case "n": out.append("\n")
                            case "t": out.append("\t")
                            default: out.append(scalars[index])
                            }
                        } else {
                            out.append(scalars[index])
                        }
                        index += 1
                    }
                    guard index < scalars.count else { throw KeyValueError.unexpectedEnd }
                    index += 1
                    return .word(String(out))
                }
                var out = String.UnicodeScalarView()
                while index < scalars.count, !CharacterSet.whitespacesAndNewlines.contains(scalars[index]),
                      !["{", "}", "\""].contains(scalars[index]) {
                    out.append(scalars[index])
                    index += 1
                }
                return .word(String(out))
            }
            return nil
        }
    }

    // MARK: appinfo.vdf

    /// Reads only the requested apps from a legacy cache or a current cache shard.
    public static func appInfo(_ data: Data, apps wanted: Set<UInt32>) throws -> [UInt32: KeyValue] {
        var reader = ByteReader(bytes: [UInt8](data))
        let magic = try reader.u32()
        _ = try reader.u32() // universe
        switch magic {
        case 0x0756_4428:
            return try legacyAppInfo(reader, strings: nil, apps: wanted)
        case 0x0756_4429:
            let table = try reader.u64()
            guard table >= reader.position, table <= reader.limit else { throw KeyValueError.malformedAppInfo }
            var tableReader = reader
            tableReader.position = Int(table)
            let count = Int(try tableReader.u32())
            let strings = try stringTable(&tableReader, count: count)
            reader.limit = Int(table)
            return try legacyAppInfo(reader, strings: strings, apps: wanted)
        case 0x0756_442A:
            return try shardedAppInfo(reader, apps: wanted)
        default:
            throw KeyValueError.unsupportedAppInfo(magic)
        }
    }

    private static func legacyAppInfo(
        _ reader: ByteReader, strings: [String]?, apps wanted: Set<UInt32>
    ) throws -> [UInt32: KeyValue] {
        var reader = reader
        var apps: [UInt32: KeyValue] = [:]
        while apps.count < wanted.count {
            let appID = try reader.u32()
            if appID == 0 { break }
            let size = Int(try reader.u32())
            var record = try reader.section(size)
            if wanted.contains(appID) {
                // Info state, timestamp, token, text hash, change number, binary hash.
                apps[appID] = decodeAppInfo(&record, headerSize: 60, strings: strings)
            }
        }
        return apps
    }

    // MARK: packageinfo.vdf

    /// The apps in the packages in Steam's cache that an account has to buy, redeem or add, by package ID.
    ///
    /// Packages without a cost are left out. They come with every account, or are there for anyone to download:
    /// package 0 has Steam's own tools, and 17906 has hundreds of games with a dedicated server.
    /// Records have no length, so one that can't be read ends the list: this throws and the caller does without.
    public static func packageApps(_ data: Data) throws -> [UInt32: Set<UInt32>] {
        var reader = ByteReader(bytes: [UInt8](data))
        let magic = try reader.u32()
        _ = try reader.u32() // universe
        let hasToken: Bool
        switch magic {
        case 0x0656_5527: hasToken = false
        case 0x0656_5528: hasToken = true
        default: throw KeyValueError.unsupportedPackageInfo(magic)
        }
        var packages: [UInt32: Set<UInt32>] = [:]
        while true {
            let packageID = try reader.u32()
            if packageID == .max { return packages }
            try reader.skip(24 + (hasToken ? 8 : 0)) // hash, change number and token
            let info = try binaryObject(&reader, strings: nil)
            let package = info[String(packageID)] ?? info
            guard let billing = package["billingtype"]?.string, billing != "0" else { continue }
            packages[packageID] = Set((package["appids"]?.children ?? [:]).values.compactMap { $0.string.flatMap(UInt32.init) })
        }
    }

    // Layout documented by https://github.com/xPaw/SteamAppInfo#shard-files-version-42.
    private static func shardedAppInfo(
        _ reader: ByteReader, apps wanted: Set<UInt32>
    ) throws -> [UInt32: KeyValue] {
        var reader = reader
        try reader.skip(8) // shard index and shard count
        let count = Int(try reader.u32())
        let indexSize = Int(try reader.u32())
        let stringCount = Int(try reader.u32())
        let stringSize = Int(try reader.u32())
        let dataSize = Int(try reader.u32())
        try reader.skip(8) // index and header checksums
        var index = try reader.section(indexSize)
        var table = try reader.section(stringSize)
        let entries = try reader.section(dataSize)
        guard count <= index.remaining / 16 else { throw KeyValueError.malformedAppInfo }
        let strings = try stringTable(&table, count: stringCount)

        var apps: [UInt32: KeyValue] = [:]
        for _ in 0 ..< count {
            let appID = try index.u32()
            let offset = Int(try index.u32())
            let size = Int(try index.u32())
            let summarySize = Int(try index.u32())
            try index.skip(summarySize)
            guard wanted.contains(appID), offset <= entries.remaining,
                  size <= entries.remaining - offset else { continue }
            var record = ByteReader(bytes: entries.bytes, position: entries.position + offset,
                                    limit: entries.position + offset + size)
            apps[appID] = decodeAppInfo(&record, headerSize: 20, strings: strings)
            if apps.count == wanted.count { break }
        }
        return apps
    }

    private static func stringTable(_ reader: inout ByteReader, count: Int) throws -> [String] {
        guard count <= reader.remaining else { throw KeyValueError.malformedAppInfo }
        var strings: [String] = []
        for _ in 0 ..< count { strings.append(try reader.cString()) }
        return strings
    }

    private static func decodeAppInfo(
        _ reader: inout ByteReader, headerSize: Int, strings: [String]?
    ) -> KeyValue? {
        do {
            try reader.skip(headerSize)
            let info = try binaryObject(&reader, strings: strings)
            return info["appinfo"] ?? info
        } catch {
            // A bad record cannot consume bytes from its neighbor.
            return nil
        }
    }

    private static func binaryObject(
        _ reader: inout ByteReader, strings: [String]?, depth: Int = 0
    ) throws -> KeyValue {
        guard depth < 128 else { throw KeyValueError.malformedAppInfo }
        var values: [String: KeyValue] = [:]
        while true {
            let kind = try reader.u8()
            if kind == 0x08 { return .object(values) }
            let key: String
            if let strings {
                let index = Int(try reader.i32())
                guard strings.indices.contains(index) else { throw KeyValueError.malformedAppInfo }
                key = strings[index]
            } else {
                key = try reader.cString()
            }
            switch kind {
            case 0x00: values[key] = try binaryObject(&reader, strings: strings, depth: depth + 1)
            case 0x01: values[key] = .string(try reader.cString())
            case 0x02: values[key] = .string(String(try reader.i32()))
            case 0x03: values[key] = .string(String(Float(bitPattern: try reader.u32())))
            case 0x07, 0x0A: values[key] = .string(String(try reader.u64()))
            default: throw KeyValueError.malformedAppInfo
            }
        }
    }

    private struct ByteReader {
        let bytes: [UInt8]
        var position: Int
        var limit: Int

        init(bytes: [UInt8], position: Int = 0, limit: Int? = nil) {
            self.bytes = bytes
            self.position = position
            self.limit = limit ?? bytes.count
        }

        var remaining: Int { limit - position }

        mutating func skip(_ count: Int) throws {
            guard count <= remaining else { throw KeyValueError.unexpectedEnd }
            position += count
        }

        mutating func section(_ count: Int) throws -> ByteReader {
            let start = position
            try skip(count)
            return ByteReader(bytes: bytes, position: start, limit: position)
        }

        mutating func take(_ count: Int) throws -> ArraySlice<UInt8> {
            let start = position
            try skip(count)
            return bytes[start ..< position]
        }

        mutating func u8() throws -> UInt8 { try take(1).first! }
        mutating func u32() throws -> UInt32 { try take(4).reversed().reduce(0) { $0 << 8 | UInt32($1) } }
        mutating func u64() throws -> UInt64 { try take(8).reversed().reduce(0) { $0 << 8 | UInt64($1) } }
        mutating func i32() throws -> Int32 { Int32(bitPattern: try u32()) }

        mutating func cString() throws -> String {
            guard let end = bytes[position ..< limit].firstIndex(of: 0) else { throw KeyValueError.unexpectedEnd }
            defer { position = end + 1 }
            return String(decoding: bytes[position ..< end], as: UTF8.self)
        }
    }
}
