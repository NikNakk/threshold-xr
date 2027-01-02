import Foundation

/// The headsets that may play over Wi-Fi, as Monado's ALVR driver reads them: names with commas
/// between them, each perhaps with an address, as in `1234.client=192.168.1.5`.
public struct WirelessHeadsets: Sendable, Equatable {
    public private(set) var entries: [String]

    public init(_ text: String?) {
        entries = (text ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    public var text: String { entries.joined(separator: ",") }
    public var names: [String] { entries.map(Self.name) }

    public static func name(_ entry: String) -> String {
        entry.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? entry
    }

    /// The names come from the network, so one that could mean more than a name is never allowed.
    public static func isName(_ name: String) -> Bool {
        !name.isEmpty && name.utf8.count < 64 && name.utf8.allSatisfy { byte in
            switch byte {
            case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"),
                 UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "."), UInt8(ascii: "-"): true
            default: false
            }
        }
    }

    public func allows(_ name: String) -> Bool { names.contains(name) }

    public mutating func allow(_ name: String) {
        if Self.isName(name), !allows(name) { entries.append(name) }
    }

    public mutating func remove(_ entry: String) { entries.removeAll { $0 == entry } }
}
