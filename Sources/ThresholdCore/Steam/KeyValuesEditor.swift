import Foundation

/// Changes one block of a KeyValues text file and leaves every other byte as it was. Steam's settings hold
/// sign-ins and much else, so they are never written out again from a parsed copy.
enum KeyValuesEditor {
    /// Sets the block `key` inside the block at `path` to these string values, or removes it when `values` is `nil`.
    /// Blocks missing from the end of `path` are added.
    static func setting(_ key: String, at path: [String], to values: KeyValuePairs<String, String>?, in text: String) throws -> String {
        let bytes = Array(text.utf8)
        var scanner = Scanner(bytes: bytes)
        let root = try scanner.children(untilClose: false)
        var children = root, parent: Node?, depth = 0
        for name in path {
            guard let next = children.first(where: { $0.matches(name) && $0.block != nil }) else { break }
            parent = next
            children = next.children
            depth += 1
        }
        guard let parent, let block = parent.block else { throw KeyValueError.unexpectedEnd }
        var start: Int, end: Int, new = ""
        func indent(_ level: Int) -> String { String(repeating: "\t", count: level) }
        func entry(level: Int) -> String {
            guard let values else { return "" }
            let lines = values.map { "\(indent(level + 1))\"\(escaped($0.key))\"\t\t\"\(escaped($0.value))\"\n" }.joined()
            return "\(indent(level))\"\(escaped(key))\"\n\(indent(level)){\n\(lines)\(indent(level))}\n"
        }
        if depth == path.count, let old = children.first(where: { $0.matches(key) }) {
            start = lineStart(old.start, bytes)
            end = lineEnd(old.end, bytes)
            new = entry(level: depth)
        } else {
            guard values != nil else { return text }
            start = lineStart(block.upperBound - 1, bytes)
            end = start
            let missing = Array(path[depth...])
            for (offset, name) in missing.enumerated() {
                new += "\(indent(depth + offset))\"\(escaped(name))\"\n\(indent(depth + offset)){\n"
            }
            new += entry(level: path.count)
            for offset in missing.indices.reversed() { new += "\(indent(depth + offset))}\n" }
            // Everything on one line: keep the new block apart from what is around it.
            if start == block.upperBound - 1, start > 0, bytes[start - 1] != 10 { new = "\n" + new }
        }
        return String(decoding: bytes[..<start] + Array(new.utf8) + bytes[end...], as: UTF8.self)
    }

    private static func escaped(_ text: String) -> String {
        text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
    }

    /// The start of the line when only indentation comes before `index`, else `index` itself.
    private static func lineStart(_ index: Int, _ bytes: [UInt8]) -> Int {
        var at = index
        while at > 0, bytes[at - 1] == 9 || bytes[at - 1] == 32 { at -= 1 }
        return at == 0 || bytes[at - 1] == 10 ? at : index
    }

    private static func lineEnd(_ index: Int, _ bytes: [UInt8]) -> Int {
        var at = index
        while at < bytes.count, [9, 13, 32].contains(bytes[at]) { at += 1 }
        return at < bytes.count && bytes[at] == 10 ? at + 1 : index
    }

    private struct Node {
        var name: String
        var start: Int
        var end: Int
        /// From just after `{` to just after `}`.
        var block: Range<Int>?
        var children: [Node] = []
        func matches(_ other: String) -> Bool { name.caseInsensitiveCompare(other) == .orderedSame }
    }

    private struct Scanner {
        let bytes: [UInt8]
        var at = 0

        enum Token { case word(String, Int), open, close }

        mutating func next() throws -> Token? {
            while at < bytes.count {
                let c = bytes[at]
                switch c {
                case 9, 10, 13, 32: at += 1
                case UInt8(ascii: "/") where at + 1 < bytes.count && bytes[at + 1] == UInt8(ascii: "/"):
                    while at < bytes.count, bytes[at] != 10 { at += 1 }
                case UInt8(ascii: "["):
                    while at < bytes.count, bytes[at] != UInt8(ascii: "]") { at += 1 }
                    at += 1
                case UInt8(ascii: "{"): at += 1; return .open
                case UInt8(ascii: "}"): at += 1; return .close
                case UInt8(ascii: "\""):
                    let start = at
                    var word: [UInt8] = []
                    at += 1
                    while at < bytes.count, bytes[at] != UInt8(ascii: "\"") {
                        if bytes[at] == UInt8(ascii: "\\") { at += 1 }
                        guard at < bytes.count else { break }
                        word.append(bytes[at])
                        at += 1
                    }
                    guard at < bytes.count else { throw KeyValueError.unexpectedEnd }
                    at += 1
                    return .word(String(decoding: word, as: UTF8.self), start)
                default:
                    let start = at
                    while at < bytes.count, ![9, 10, 13, 32, UInt8(ascii: "{"), UInt8(ascii: "}"), UInt8(ascii: "\"")].contains(bytes[at]) { at += 1 }
                    return .word(String(decoding: bytes[start ..< at], as: UTF8.self), start)
                }
            }
            return nil
        }

        mutating func children(untilClose: Bool) throws -> [Node] {
            var nodes: [Node] = []
            while let token = try next() {
                switch token {
                case .close:
                    guard untilClose else { throw KeyValueError.unexpectedToken("}") }
                    return nodes
                case .open: throw KeyValueError.unexpectedToken("{")
                case let .word(name, start):
                    guard let value = try next() else { throw KeyValueError.unexpectedEnd }
                    switch value {
                    case .close: throw KeyValueError.unexpectedToken("}")
                    case .word: nodes.append(Node(name: name, start: start, end: at))
                    case .open:
                        let inside = at
                        let children = try children(untilClose: true)
                        nodes.append(Node(name: name, start: start, end: at, block: inside ..< at, children: children))
                    }
                }
            }
            guard !untilClose else { throw KeyValueError.unexpectedEnd }
            return nodes
        }
    }
}
