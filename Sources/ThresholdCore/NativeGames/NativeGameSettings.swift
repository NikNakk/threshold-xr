import Foundation

/// A game's settings as the package lists them, the same as its headset menu.
public struct NativeGameSettings: Sendable, Equatable, Decodable {
    public enum Kind: String, Sendable, Decodable { case toggle, number, choice, console }

    /// A toggle's, number's or choice's value. Nil for a console variable is the game's own.
    public enum Value: Sendable, Hashable {
        case bool(Bool), number(Double), text(String)

        init?(json: Any?) {
            switch json {
            case let text as String: self = .text(text)
            case let number as NSNumber:
                self = CFGetTypeID(number) == CFBooleanGetTypeID() ? .bool(number.boolValue) : .number(number.doubleValue)
            default: return nil
            }
        }

        /// Written as a decimal, so 0.6 is not stored as 0.59999999999999998.
        var json: Any {
            switch self {
            case let .bool(value): return value
            case let .text(value): return value
            case let .number(value): return NSDecimalNumber(string: String(format: "%.6g", locale: Locale(identifier: "en_US_POSIX"), value))
            }
        }
    }

    public struct Choice: Sendable, Equatable, Hashable { public var value: Value; public var label: String }

    public struct Setting: Sendable, Equatable, Identifiable, Decodable {
        public var name: String
        public var label: String
        public var section: String
        /// The patch it belongs to; nil for a console variable.
        public var patch: String?
        public var kind: Kind
        public var initial: Value?
        public var choices: [Choice]
        public var minimum: Double?
        public var maximum: Double?
        public var unit: String

        public var id: String { patch.map { "\($0).\(name)" } ?? name }

        enum CodingKeys: String, CodingKey {
            case name, label, section, patch, kind, choices, min, max, unit
            case initial = "default"
        }
        private struct RawChoice: Decodable { var value: Value; var label: String }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            name = try c.decode(String.self, forKey: .name)
            label = try c.decode(String.self, forKey: .label)
            section = try c.decode(String.self, forKey: .section)
            patch = try c.decodeIfPresent(String.self, forKey: .patch)
            kind = try c.decode(Kind.self, forKey: .kind)
            initial = try c.decodeIfPresent(Value.self, forKey: .initial)
            choices = try (c.decodeIfPresent([RawChoice].self, forKey: .choices) ?? []).map { Choice(value: $0.value, label: $0.label) }
            minimum = try c.decodeIfPresent(Double.self, forKey: .min)
            maximum = try c.decodeIfPresent(Double.self, forKey: .max)
            unit = try c.decodeIfPresent(String.self, forKey: .unit) ?? ""
            guard (patch == nil) == (kind == .console), initial.map(accepts) ?? (kind == .console) else {
                throw DecodingError.dataCorruptedError(forKey: .initial, in: c, debugDescription: "\(name) has no usable default.")
            }
        }

        public func accepts(_ value: Value) -> Bool {
            switch (kind, value) {
            case (.toggle, .bool): return true
            case (.choice, .text): return choices.contains { $0.value == value }
            case let (.number, .number(number)), let (.console, .number(number)):
                return number.isFinite && number >= minimum ?? -.infinity && number <= maximum ?? .infinity
            default: return false
            }
        }

        public func label(for value: Value?) -> String {
            guard let value else { return "Game's own" }
            if let known = choices.first(where: { $0.value == value }) { return known.label }
            switch value {
            case let .bool(on): return on ? "On" : "Off"
            case let .text(text): return text
            case let .number(number): return SettingValue.format(number) + unit
            }
        }
    }

    public static let schema = "threshold-xr/native-game-settings-1"
    public var schema: String
    public var bundleID: String
    public var executable: String
    public var profileSchema: String
    public var settings: [Setting]

    enum CodingKeys: String, CodingKey {
        case schema, executable, settings
        case bundleID = "bundle_id"
        case profileSchema = "profile_schema"
    }

    public static func read(_ url: URL) throws -> NativeGameSettings {
        let settings = try JSONDecoder().decode(NativeGameSettings.self, from: Data(contentsOf: url))
        guard settings.schema == schema, settings.profileSchema == NativeGameProfile.schema else {
            throw NativeGameProfile.Problem.newer
        }
        return settings
    }

    /// The sections in order, each once.
    public var sections: [(title: String, settings: [Setting])] {
        var titles: [String] = []
        for setting in settings where !titles.contains(setting.section) { titles.append(setting.section) }
        return titles.map { title in (title, settings.filter { $0.section == title }) }
    }
}

extension NativeGameSettings.Value: Decodable {
    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let value = try? c.decode(Bool.self) { self = .bool(value) }
        else if let value = try? c.decode(Double.self) { self = .number(value) }
        else { self = .text(try c.decode(String.self)) }
    }
}

/// What the player has changed for one game. The game's headset menu reads and
/// writes the same file; anything here that neither knows is kept.
public struct NativeGameProfile: @unchecked Sendable {
    public static let schema = "threshold-xr/native-game-1"

    public enum Problem: Error, LocalizedError, Sendable, Equatable {
        case notAProfile(String), changed, newer

        public var errorDescription: String? {
            switch self {
            case let .notAProfile(path): return "\(path) is not a game profile, so it was left alone."
            case .changed: return "The game's settings changed since this was opened, perhaps from its headset menu. Open it again."
            case .newer: return "These settings are for another version of Threshold XR."
            }
        }
    }

    private var json: [String: Any] = [:]
    /// The file as read, to notice a change by the headset menu. Nil: there was none.
    private var original: Data?

    public init() {}

    public static func read(_ url: URL) throws -> NativeGameProfile {
        var profile = NativeGameProfile()
        guard FileProbe.exists(url) else { return profile }
        let data = try Data(contentsOf: url)
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              json["schema"] as? String == schema else { throw Problem.notAProfile(url.path) }
        profile.json = json
        profile.original = data
        return profile
    }

    private func section(_ setting: NativeGameSettings.Setting) -> [String: Any] {
        guard let patch = setting.patch else { return json["console"] as? [String: Any] ?? [:] }
        return (json["patches"] as? [String: Any])?[patch] as? [String: Any] ?? [:]
    }

    /// The stored value, or the default when there is none the setting accepts.
    public func value(_ setting: NativeGameSettings.Setting) -> NativeGameSettings.Value? {
        guard let stored = NativeGameSettings.Value(json: section(setting)[setting.name]), setting.accepts(stored) else { return setting.initial }
        return stored
    }

    /// Stores a value, or nothing when it is the default.
    public mutating func set(_ value: NativeGameSettings.Value?, for setting: NativeGameSettings.Setting) {
        if let value, !setting.accepts(value) { return }
        var changed = section(setting)
        changed[setting.name] = value == setting.initial ? nil : value?.json
        if let patch = setting.patch {
            var patches = json["patches"] as? [String: Any] ?? [:]
            patches[patch] = changed.isEmpty ? nil : changed
            json["patches"] = patches
        } else {
            json["console"] = changed
        }
    }

    public var resolution: NativeGameResolution? {
        get { ((json["launch"] as? [String: Any])?["resolution"] as? String).flatMap(NativeGameResolution.init) }
        set {
            var launch = json["launch"] as? [String: Any] ?? [:]
            launch["resolution"] = newValue?.text
            json["launch"] = launch.isEmpty ? nil : launch
        }
    }

    public mutating func write(to url: URL, settings: NativeGameSettings) throws {
        let now = FileProbe.exists(url) ? try Data(contentsOf: url) : nil
        guard now == original else { throw Problem.changed }
        json["schema"] = Self.schema
        json["game"] = ["bundle_id": settings.bundleID, "executable": settings.executable]
        let data = try JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
        original = data
    }
}
