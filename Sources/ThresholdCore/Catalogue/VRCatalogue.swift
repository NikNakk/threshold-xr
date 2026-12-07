import Foundation

/// The VR game catalogue (`catalogue/catalogue.json`, schema `threshold-xr/vr-catalogue-1`):
/// games, the ways to play each in VR, and what Threshold XR has run. Only the fields the
/// app shows are decoded; the rest of the file is ignored, so the catalogue can grow
/// without breaking older builds.
///
/// Its contents are imported from community sources and reviewed in pull requests, but
/// are still treated as data: links are offered only when they are https, and nothing in
/// it is downloaded or run.
public struct VRCatalogue: Decodable, Sendable {
    public var games: [Game]
    public var implementations: [Implementation]
    public var sources: [Source]
    /// The compatibility records the catalogue was built from, by name only.
    public var compatibility: [RecordName]

    public struct RecordName: Decodable, Sendable, Hashable {
        public var game: String
        public var id: String
        public var ref: String { "\(game)/\(id)" }
    }

    public static let schema = "threshold-xr/vr-catalogue-1"

    public struct Source: Decodable, Sendable, Hashable {
        public var id: String
        public var name: String
        public var licence: String?
        public var url: String?
        public var records: Int?
    }

    public struct Game: Decodable, Sendable, Hashable, Identifiable {
        public var id: String
        public var name: String
        /// `unresolved` when no store product could be tied to it with confidence.
        public var identity: String?
        public var editions: [Edition]

        public var isResolved: Bool { identity != "unresolved" }
    }

    public struct Edition: Decodable, Sendable, Hashable {
        public var id: String
        /// Store name to product IDs; IDs are kept as strings (Steam's are numbers).
        public var stores: [String: [String]]
        public var platforms: [String]?
        public var nativeVR: String?

        enum CodingKeys: String, CodingKey {
            case id, stores, platforms
            case nativeVR = "native_vr"
        }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            id = try container.decode(String.self, forKey: .id)
            platforms = try container.decodeIfPresent([String].self, forKey: .platforms)
            nativeVR = try container.decodeIfPresent(String.self, forKey: .nativeVR)
            let raw = try container.decodeIfPresent([String: [StoreID]].self, forKey: .stores) ?? [:]
            var stores: [String: [String]] = [:]
            for (store, ids) in raw {
                for id in ids {
                    // `other` lists {store, id} objects for stores without their own key.
                    stores[id.store ?? store, default: []].append(id.value)
                }
            }
            self.stores = stores
        }
    }

    /// A store product ID: a number, a string, or `{"store": ..., "id": ...}`.
    struct StoreID: Decodable {
        var store: String?
        var value: String

        enum CodingKeys: String, CodingKey { case store, id }

        init(from decoder: Decoder) throws {
            if let single = try? decoder.singleValueContainer() {
                if let number = try? single.decode(Int64.self) { value = String(number); return }
                if let text = try? single.decode(String.self) { value = text; return }
            }
            let container = try decoder.container(keyedBy: CodingKeys.self)
            store = try container.decode(String.self, forKey: .store)
            if let number = try? container.decode(Int64.self, forKey: .id) { value = String(number) }
            else { value = try container.decode(String.self, forKey: .id) }
        }
    }

    public struct Implementation: Decodable, Sendable, Hashable, Identifiable {
        public var id: String
        public var game: String
        public var name: String
        public var type: Kind
        /// The editions it works with; nil when the catalogue does not say.
        public var editions: [String]?
        public var description: String?
        public var xr: XR?
        public var project: Project?
        public var distribution: Distribution?
        public var licence: String?
        public var maturity: String?
        public var txr: [Result]?
        /// Set when the route comes from a listing nobody has checked, such as awesome-flat2vr:
        /// a person matched it to the game, but its details are as the listing gives them.
        public var listing: Listing?

        public struct Listing: Decodable, Sendable, Hashable {
            public var source: String
            /// `bot` when the listing's own discovery bot wrote it.
            public var addedBy: String?
            /// When the listing last confirmed the version.
            public var checked: String?

            enum CodingKeys: String, CodingKey {
                case source
                case addedBy = "added_by"
                case checked
            }
        }

        public struct XR: Decodable, Sendable, Hashable {
            public var apis: [String]?
            public var motionControls: String?

            enum CodingKeys: String, CodingKey {
                case apis
                case motionControls = "motion_controls"
            }
        }

        public struct Project: Decodable, Sendable, Hashable {
            public var homepage: String?
            public var repository: String?
        }

        public struct Distribution: Decodable, Sendable, Hashable {
            public var kind: String?
            public var steamAppID: UInt32?

            enum CodingKeys: String, CodingKey {
                case kind
                case steamAppID = "steam_appid"
            }
        }

        /// The latest Threshold XR result for one route (see the compatibility schema).
        public struct Result: Decodable, Sendable, Hashable {
            public var route: String
            public var status: Status
            public var record: String
            public var date: String
            public var basis: String?
            public var regression: Bool?
            /// Recorded on this Mac and not yet in the catalogue (see `applying(localResults:)`).
            public var isLocal = false

            enum CodingKeys: String, CodingKey { case route, status, record, date, basis, regression }
        }

        /// Whether a result recorded on this Mac is shown.
        public var hasLocalResult: Bool { txr?.contains { $0.isLocal } ?? false }

        /// The best Threshold XR status across routes; `.untested` without results.
        public var bestStatus: Status {
            txr?.map(\.status).max() ?? .untested
        }

        public var hasRegression: Bool { txr?.contains { $0.regression == true } ?? false }

        /// The project's page: its homepage, else its GitHub repository. Only https links
        /// are offered, since the catalogue is imported data.
        public var link: URL? {
            if let homepage = project?.homepage, let url = URL(string: homepage), url.scheme == "https", url.host != nil {
                return url
            }
            if let repository = project?.repository,
               repository.range(of: #"^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$"#, options: .regularExpression) != nil {
                return URL(string: "https://github.com/\(repository)")
            }
            return nil
        }

        public var isWorkInProgress: Bool { maturity == "wip" }
    }

    public enum Kind: String, Decodable, Sendable, Hashable, CaseIterable {
        case native
        case dedicatedMod = "dedicated_mod"
        case uevr
        case engineReplacement = "engine_replacement"
        case genericInjector = "generic_injector"
        case other

        public init(from decoder: Decoder) throws {
            self = Kind(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .other
        }

        public var title: String {
            switch self {
            case .native: "Built-in VR"
            case .dedicatedMod: "VR mod"
            case .uevr: "UEVR"
            case .engineReplacement: "Engine replacement"
            case .genericInjector: "VR injector"
            case .other: "Other"
            }
        }
    }

    /// Threshold XR compatibility, in rank order.
    public enum Status: String, Decodable, Sendable, Hashable, CaseIterable, Comparable {
        case untested, blocked, launches
        case vrFunctional = "vr_functional"
        case playable, verified

        public init(from decoder: Decoder) throws {
            self = Status(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .untested
        }

        var rank: Int { Self.allCases.firstIndex(of: self) ?? 0 }

        public static func < (lhs: Status, rhs: Status) -> Bool { lhs.rank < rhs.rank }

        public var title: String {
            switch self {
            case .untested: "Not tested"
            case .blocked: "Blocked"
            case .launches: "Launches"
            case .vrFunctional: "Works in VR"
            case .playable: "Playable"
            case .verified: "Verified"
            }
        }
    }

    /// A route title for a compatibility result.
    public static func routeTitle(_ route: String) -> String {
        switch route {
        case "linux-guest": "Linux guest"
        case "android-guest": "Android guest"
        case "notproton": "NotProton"
        case "wine": "Wine"
        case "macos-native": "Mac"
        case "steam-launcher": "Steam"
        default: route
        }
    }

    public init(games: [Game], implementations: [Implementation], sources: [Source] = [], compatibility: [RecordName] = []) {
        self.games = games
        self.implementations = implementations
        self.sources = sources
        self.compatibility = compatibility
    }

    enum CodingKeys: String, CodingKey { case schema, games, implementations, sources, compatibility }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let schema = try container.decode(String.self, forKey: .schema)
        guard schema == Self.schema else {
            throw DecodingError.dataCorruptedError(forKey: .schema, in: container,
                                                   debugDescription: "Unsupported catalogue schema \(schema).")
        }
        games = try container.decode([Game].self, forKey: .games)
        implementations = try container.decode([Implementation].self, forKey: .implementations)
        sources = try container.decodeIfPresent([Source].self, forKey: .sources) ?? []
        compatibility = try container.decodeIfPresent([RecordName].self, forKey: .compatibility) ?? []
    }

    public static func load(_ url: URL) throws -> VRCatalogue {
        try JSONDecoder().decode(VRCatalogue.self, from: Data(contentsOf: url))
    }

    // MARK: Lookup

    /// Implementations by game, each list sorted with tested and built-in routes first.
    public func implementationsByGame() -> [String: [Implementation]] {
        Dictionary(grouping: implementations, by: \.game).mapValues { list in
            list.sorted { a, b in
                if a.bestStatus != b.bestStatus { return a.bestStatus > b.bestStatus }
                if (a.type == .native) != (b.type == .native) { return a.type == .native }
                return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
            }
        }
    }
}
