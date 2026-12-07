import Foundation

/// One Threshold XR compatibility result (`threshold-xr/vr-compatibility-1`), as the
/// catalogue keeps them in `catalogue/compatibility/<game>/<id>.json`. Only the fields
/// the app writes or shows are modelled; nil fields are left out of the file.
public struct CompatibilityRecord: Codable, Sendable, Hashable, Identifiable {
    public static let schemaID = "threshold-xr/vr-compatibility-1"

    public var schema: String = CompatibilityRecord.schemaID
    public var id: String
    public var game: String
    public var edition: String?
    public var implementation: String
    public var status: VRCatalogue.Status
    public var basis: String = "observed"
    public var recorded: String
    public var observed: String?
    public var durationSeconds: Double?
    public var route: String
    public var environment: Environment?
    public var issues: [Issue]?
    public var evidence: [Evidence]
    public var notes: String?

    public struct Environment: Codable, Sendable, Hashable {
        public var thresholdXR: App?
        public var macos: String?
        public var mac: String?
        public var headset: Headset?
        public var foveation: Foveation?

        public struct App: Codable, Sendable, Hashable {
            public var version: String?
            public init(version: String?) { self.version = version }
        }

        public struct Headset: Codable, Sendable, Hashable {
            public var model: String?
            public init(model: String?) { self.model = model }
        }

        public struct Foveation: Codable, Sendable, Hashable {
            /// `off`, `fixed` or `eye-tracked`.
            public var mode: String?
            public init(mode: String?) { self.mode = mode }
        }

        enum CodingKeys: String, CodingKey {
            case thresholdXR = "threshold_xr"
            case macos, mac, headset, foveation
        }

        public init(thresholdXR: App? = nil, macos: String? = nil, mac: String? = nil,
                    headset: Headset? = nil, foveation: Foveation? = nil) {
            self.thresholdXR = thresholdXR
            self.macos = macos
            self.mac = mac
            self.headset = headset
            self.foveation = foveation
        }
    }

    public struct Issue: Codable, Sendable, Hashable {
        public var summary: String
        public init(summary: String) { self.summary = summary }
    }

    public struct Evidence: Codable, Sendable, Hashable {
        public var kind: String
        public var ref: String
        public var note: String?
        public init(kind: String, ref: String, note: String? = nil) {
            self.kind = kind
            self.ref = ref
            self.note = note
        }
    }

    enum CodingKeys: String, CodingKey {
        case schema, id, game, edition, implementation, status, basis, recorded, observed
        case durationSeconds = "duration_seconds"
        case route, environment, issues, evidence, notes
    }

    public init(id: String, game: String, edition: String? = nil, implementation: String,
                status: VRCatalogue.Status, recorded: String, observed: String? = nil,
                durationSeconds: Double? = nil, route: String, environment: Environment? = nil,
                issues: [Issue]? = nil, evidence: [Evidence], notes: String? = nil) {
        self.id = id
        self.game = game
        self.edition = edition
        self.implementation = implementation
        self.status = status
        self.recorded = recorded
        self.observed = observed
        self.durationSeconds = durationSeconds
        self.route = route
        self.environment = environment
        self.issues = issues
        self.evidence = evidence
        self.notes = notes
    }

    /// The catalogue-wide name, `game/id`, which is also its path below `compatibility/`.
    public var ref: String { "\(game)/\(id)" }

    /// When the run happened, else when it was recorded.
    public var date: String { observed ?? recorded }

    /// The routes a result can be recorded for, in the order the form offers them.
    public static let routes = ["notproton", "wine", "macos-native", "linux-guest", "android-guest", "steam-launcher"]

    /// The statuses someone can record from a run (`untested` is for proposed records).
    public static let recordableStatuses: [VRCatalogue.Status] = [.blocked, .launches, .vrFunctional, .playable, .verified]

    /// An ID in the catalogue's style: the run's date, the route and the implementation,
    /// such as `2026-12-07-notproton-black-mesa-vr-macos`.
    public static func makeID(date: String, route: String, implementation: String) -> String {
        let name = implementation.split(separator: "/").last.map(String.init) ?? implementation
        return slug("\(date)-\(route)-\(name)")
    }

    static func slug(_ text: String) -> String {
        var result = ""
        for scalar in text.lowercased().unicodeScalars {
            if ("a"..."z").contains(scalar) || ("0"..."9").contains(scalar) || scalar == "." {
                result.unicodeScalars.append(scalar)
            } else if !result.isEmpty, result.last != "-" {
                result.append("-")
            }
        }
        while result.last == "-" || result.last == "." { result.removeLast() }
        return result.isEmpty ? "result" : result
    }

    /// `YYYY-MM-DD` in the user's time zone.
    public static func day(_ date: Date, timeZone: TimeZone = .current) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }
}

extension VRCatalogue.Status: Encodable {}

/// Results recorded in the app, kept in
/// `~/Library/Application Support/Threshold XR/VR Catalogue/Results/<game>/<id>.json`
/// in the catalogue's own format. They show on the catalogue page straight away; to
/// publish them, `vrcat.py import-results` validates and copies them into
/// `catalogue/compatibility/` for review in a pull request.
public enum CompatibilityResults {
    public static func folder(context: DiscoveryContext) -> URL {
        context.support("VR Catalogue/Results")
    }

    public static func url(for record: CompatibilityRecord, context: DiscoveryContext) -> URL {
        folder(context: context).appending(path: record.game).appending(path: "\(record.id).json")
    }

    /// Every readable record; files that are not records are skipped.
    public static func load(context: DiscoveryContext) -> [CompatibilityRecord] {
        let root = folder(context: context)
        let manager = FileManager.default
        guard let games = try? manager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { return [] }
        var records: [CompatibilityRecord] = []
        for game in games {
            guard let files = try? manager.contentsOfDirectory(at: game, includingPropertiesForKeys: nil) else { continue }
            for file in files where file.pathExtension == "json" {
                guard let data = try? Data(contentsOf: file),
                      let record = try? JSONDecoder().decode(CompatibilityRecord.self, from: data),
                      record.schema == CompatibilityRecord.schemaID,
                      record.game == game.lastPathComponent,
                      record.id == file.deletingPathExtension().lastPathComponent
                else { continue }
                records.append(record)
            }
        }
        return records.sorted { ($0.date, $0.ref) < ($1.date, $1.ref) }
    }

    public static func save(_ record: CompatibilityRecord, context: DiscoveryContext) throws {
        let url = url(for: record, context: context)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try encode(record).write(to: url, options: .atomic)
    }

    public static func delete(_ record: CompatibilityRecord, context: DiscoveryContext) throws {
        let url = url(for: record, context: context)
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
    }

    public static func encode(_ record: CompatibilityRecord) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        var data = try encoder.encode(record)
        data.append(0x0A)
        return data
    }
}

extension VRCatalogue {
    /// The catalogue with results recorded on this Mac merged into each implementation's
    /// summary, mirroring `summarise` in `vrcat`'s build: per route, the latest observed
    /// result wins, and one that ranks below an earlier result is a regression. Records
    /// the catalogue already has (by `game/id`) are left out, so an imported result
    /// does not count twice.
    public func applying(localResults: [CompatibilityRecord]) -> VRCatalogue {
        let known = Set(compatibility.map(\.ref))
        let local = localResults.filter { !known.contains($0.ref) && $0.basis == "observed" }
        guard !local.isEmpty else { return self }
        var copy = self
        let byImplementation = Dictionary(grouping: local, by: \.implementation)
        for index in copy.implementations.indices {
            let implementation = copy.implementations[index]
            guard let records = byImplementation[implementation.id] else { continue }
            var results = implementation.txr ?? []
            for (route, runs) in Dictionary(grouping: records, by: \.route) {
                guard let latest = runs.max(by: { ($0.date, $0.ref) < ($1.date, $1.ref) }) else { continue }
                let existing = results.firstIndex { $0.route == route }
                if let existing, results[existing].basis == "observed", results[existing].date > latest.date { continue }
                let earlier = runs.filter { $0 != latest }.map(\.status) + (existing.flatMap { results[$0].basis == "observed" ? [results[$0].status] : nil } ?? [])
                var entry = Implementation.Result(route: route, status: latest.status, record: latest.ref,
                                                  date: latest.date, basis: "observed")
                entry.isLocal = true
                if let best = earlier.max(), latest.status < best { entry.regression = true }
                if let existing { results[existing] = entry } else { results.append(entry) }
            }
            copy.implementations[index].txr = results.sorted { $0.route < $1.route }
        }
        return copy
    }
}

extension CompatibilityResults {
    /// The route a new result most likely used: NotProton when macOS Steam maps one of
    /// the game's apps to it, the Mac build for a game's own VR when it has one, else
    /// NotProton, which is how Threshold XR runs Windows games today.
    public static func suggestedRoute(game: VRCatalogue.Game, implementation: VRCatalogue.Implementation,
                                      context: DiscoveryContext) -> String {
        var appIDs = game.editions.flatMap { $0.stores["steam"] ?? [] }.compactMap(UInt32.init)
        if let conversion = implementation.distribution?.steamAppID { appIDs.append(conversion) }
        let settings = SteamSettings.read(steam: SteamLibrary.root(context: context))
        if appIDs.contains(where: settings.usesNotProton) { return "notproton" }
        if implementation.type == .native,
           game.editions.contains(where: { $0.platforms?.contains("macos") == true }) {
            return "macos-native"
        }
        return "notproton"
    }

    /// This Mac's model identifier, such as `Mac16,8`.
    public static func macModel() -> String? {
        var size = 0
        guard sysctlbyname("hw.model", nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname("hw.model", &buffer, &size, nil, 0) == 0 else { return nil }
        return String(decoding: buffer.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
    }

    /// `macOS 27.2 (Build 27C5)` style.
    public static func macOSVersion() -> String {
        let text = ProcessInfo.processInfo.operatingSystemVersionString
        return text.hasPrefix("Version ") ? "macOS " + text.dropFirst("Version ".count) : "macOS " + text
    }
}
