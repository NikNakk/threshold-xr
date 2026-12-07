import Foundation

/// A game the user has, from one store.
public struct OwnedGame: Codable, Sendable, Hashable {
    /// `steam`, `gog`, `epic`, `itch`, `microsoft` or another store name.
    public var store: String
    public var id: String
    public var name: String?

    public init(store: String, id: String, name: String? = nil) {
        self.store = store
        self.id = id
        self.name = name
    }
}

/// The games to match against the VR catalogue: what macOS Steam has installed, plus
/// a list the user imported (a Steam library export, or `threshold-xr/game-library-1`
/// for GOG, Epic and other stores).
///
/// An imported list is saved in the store-neutral format with store, ID and name
/// only: account IDs and export times in the original are not kept.
public enum GameLibrary {
    public static let schema = "threshold-xr/game-library-1"

    public static func importedURL(context: DiscoveryContext) -> URL {
        context.support("VR Catalogue/library.json")
    }

    /// Installed macOS Steam apps, VR or not, so flat games with a VR mod match too.
    public static func installedSteamGames(context: DiscoveryContext) -> [OwnedGame] {
        SteamLibrary.installedApps(steam: SteamLibrary.root(context: context))
            .map { OwnedGame(store: "steam", id: String($0.key), name: $0.value.name) }
            .sorted { $0.id < $1.id }
    }

    /// The games in macOS Steam's library on this Mac, installed or not, read offline from
    /// Steam's own files with no sign-in, API key or export (see `SteamLibrary.libraryApps`).
    public static func steamLibraryGames(context: DiscoveryContext) -> [OwnedGame] {
        SteamLibrary.libraryApps(context: context)
            .map { OwnedGame(store: "steam", id: String($0.appID), name: $0.name) }
    }

    public static func imported(context: DiscoveryContext) -> [OwnedGame] {
        guard let data = try? Data(contentsOf: importedURL(context: context)) else { return [] }
        return (try? parse(data)) ?? []
    }

    /// Reads a library export and saves its games in the store-neutral format.
    @discardableResult
    public static func importList(from url: URL, context: DiscoveryContext) throws -> [OwnedGame] {
        let games = try parse(Data(contentsOf: url))
        let destination = importedURL(context: context)
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        let document = Document(schema: schema, games: games)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(document).write(to: destination, options: .atomic)
        return games
    }

    public static func forgetImported(context: DiscoveryContext) throws {
        let url = importedURL(context: context)
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
    }

    private struct Document: Codable {
        var schema: String
        var games: [OwnedGame]
    }

    public struct ImportError: LocalizedError {
        public var errorDescription: String?
    }

    /// A Steam export (`{"games": [{"appid": 620}]}`) or `threshold-xr/game-library-1`
    /// (`{"schema": ..., "games": [{"store": "gog", "id": "1207658930"}]}`).
    public static func parse(_ data: Data) throws -> [OwnedGame] {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let games = object["games"] as? [Any]
        else { throw ImportError(errorDescription: "The file is not a game library: it has no games list.") }
        let generic = object["schema"] as? String == schema
        if let other = object["schema"] as? String, !generic {
            throw ImportError(errorDescription: "The file's format, \(other), is not one Threshold XR reads.")
        }
        var seen = Set<String>()
        var owned: [OwnedGame] = []
        for case let game as [String: Any] in games {
            let store: String?
            let id: String?
            if generic {
                store = game["store"] as? String
                id = identifier(game["id"])
            } else {
                store = "steam"
                id = identifier(game["appid"])
            }
            guard let store, !store.isEmpty, let id, !id.isEmpty, seen.insert("\(store)\u{0}\(id)").inserted else { continue }
            owned.append(OwnedGame(store: store, id: id, name: game["name"] as? String))
        }
        guard !owned.isEmpty else {
            throw ImportError(errorDescription: "The file lists no games Threshold XR can read.")
        }
        return owned
    }

    private static func identifier(_ value: Any?) -> String? {
        switch value {
        case let text as String: return text
        case let number as NSNumber where CFGetTypeID(number) != CFBooleanGetTypeID():
            return number.stringValue
        default: return nil
        }
    }
}

/// A game the user has that the catalogue knows a VR route for.
public struct VRCatalogueMatch: Sendable, Hashable, Identifiable {
    public var game: VRCatalogue.Game
    /// How the user has it: the stores and IDs that matched.
    public var owned: [OwnedGame]
    /// Routes for an edition the user has, or whose editions the catalogue does not record.
    public var implementations: [VRCatalogue.Implementation]
    /// Routes for an edition the user does not have (Skyrim VR's mods for Skyrim SE owners).
    public var otherEditions: [VRCatalogue.Implementation]

    public var id: String { game.id }

    public var bestStatus: VRCatalogue.Status {
        implementations.map(\.bestStatus).max() ?? .untested
    }
}

extension VRCatalogue {
    /// The user's games that have a VR route, by name. Mirrors `vrcat.py match`: a game
    /// is found through any edition's store IDs, or through a separately distributed
    /// VR conversion (such as HL2VR's own Steam app) the user has.
    public func matches(_ owned: [OwnedGame]) -> [VRCatalogueMatch] {
        var byStore: [String: (game: String, edition: String)] = [:]
        for game in games {
            for edition in game.editions {
                for (store, ids) in edition.stores {
                    for id in ids { byStore["\(store)\u{0}\(id)"] = (game.id, edition.id) }
                }
            }
        }
        var conversions: [String: Implementation] = [:]
        for implementation in implementations where implementation.type != .native {
            if let appID = implementation.distribution?.steamAppID { conversions[String(appID)] = implementation }
        }
        let gamesByID = Dictionary(games.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let byGame = implementationsByGame()

        // Which editions of each game the user has; nil means "a conversion app only".
        var editions: [String: Set<String?>] = [:]
        var how: [String: [OwnedGame]] = [:]
        var seen = Set<String>()
        // The same game can come from several lists (installed, library, imported): once each.
        for game in owned where seen.insert("\(game.store)\u{0}\(game.id)").inserted {
            if let hit = byStore["\(game.store)\u{0}\(game.id)"] {
                editions[hit.game, default: []].insert(hit.edition)
                how[hit.game, default: []].append(game)
            } else if game.store == "steam", let conversion = conversions[game.id] {
                editions[conversion.game, default: []].insert(nil)
                how[conversion.game, default: []].append(game)
            }
        }

        var result: [VRCatalogueMatch] = []
        for (gameID, owns) in editions {
            guard let game = gamesByID[gameID] else { continue }
            let ownedEditions = Set(owns.compactMap { $0 })
            var available: [Implementation] = []
            var other: [Implementation] = []
            for implementation in byGame[gameID] ?? [] {
                guard let supported = implementation.editions else { available.append(implementation); continue }
                if owns.contains(nil) && ownedEditions.isEmpty
                    || !ownedEditions.isDisjoint(with: supported)
                    || how[gameID]?.contains(where: { $0.store == "steam" && $0.id == implementation.distribution?.steamAppID.map(String.init) }) == true {
                    available.append(implementation)
                } else {
                    other.append(implementation)
                }
            }
            guard !available.isEmpty || !other.isEmpty else { continue }
            result.append(VRCatalogueMatch(game: game, owned: how[gameID] ?? [], implementations: available, otherEditions: other))
        }
        return result.sorted {
            let order = $0.game.name.localizedCaseInsensitiveCompare($1.game.name)
            return order == .orderedSame ? $0.game.id < $1.game.id : order == .orderedAscending
        }
    }
}
