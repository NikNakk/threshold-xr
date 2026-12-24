import Foundation

/// How a game with a VR mod is started.
public enum GamePlayMode: String, Codable, Sendable, Hashable, CaseIterable {
    case vr, flat
}

/// How Threshold XR sets up one flat game for VR: the mod's files, the game builds it was tested with,
/// and the settings each way of playing uses. Recipes ship inside the app, so only games tested with
/// Threshold XR are offered (docs/game-setup.md).
public struct GameRecipe: Sendable, Hashable, Decodable, Identifiable {
    public struct File: Sendable, Hashable, Decodable {
        /// Its name in the game's folder, and the name of the asset in the mod's release.
        public var path: String
        public var size: Int64
        public var sha256: String
    }

    public struct Mod: Sendable, Hashable, Decodable {
        public var name: String
        public var version: String
        public var repository: String
        public var tag: String
        /// False until the mod is published and may be shared; only developer options then offer it.
        public var released: Bool?
        public var files: [File]
        /// Where the mod needs an OpenXR loader, copied from the installed Threshold XR plugin.
        public var openXRLoader: String?
        /// Files the mod writes: logs go with it, settings stay for the next install.
        public var logs: [String]
        public var settings: [String]
        /// Wine DLL overrides that let the game load the mod.
        public var dllOverrides: String?

        enum CodingKeys: String, CodingKey {
            case name, version, repository, tag, released, files, logs, settings
            case openXRLoader = "openxr_loader"
            case dllOverrides = "dll_overrides"
        }

        public var isReleased: Bool { released ?? true }
        /// Every file Threshold XR puts in the game's folder.
        public var paths: [String] { files.map(\.path) + (openXRLoader.map { [$0] } ?? []) }
        public var page: URL { URL(string: "https://github.com/\(repository)")! }
        func assetURL(_ file: File) -> URL {
            URL(string: "https://github.com/\(repository)/releases/download/\(tag)/\(file.path)")!
        }
    }

    public struct Mode: Sendable, Hashable, Decodable {
        public var env: [String: String]
        public var foveationEnv: [String: String]?

        enum CodingKeys: String, CodingKey {
            case env
            case foveationEnv = "foveation_env"
        }
    }

    public static let schema = "threshold-xr/game-recipe-1"

    public var schema: String
    public var id: String
    public var name: String
    public var steamAppID: UInt32
    /// The game's main program, seen once NotProton has read its settings.
    public var executable: String
    /// The Steam builds the mod was tested with.
    public var builds: [String]
    public var mod: Mod
    /// Set for a Mac game, whose VR version is a separate copy. Other recipes are Windows games.
    public var macCopy: MacCopy?
    public var vr: Mode
    public var flat: Mode

    enum CodingKeys: String, CodingKey {
        case schema, id, name, executable, builds, mod, vr, flat
        case steamAppID = "steam_app_id"
        case macCopy = "mac_copy"
    }

    /// Reads one recipe and checks everything that later becomes a path, a URL or a NotProton setting.
    public static func decode(_ data: Data) throws -> GameRecipe {
        let recipe = try JSONDecoder().decode(GameRecipe.self, from: data)
        func fileName(_ name: String) -> Bool { ReleaseRepository.token(name) && !name.hasPrefix(".") }
        func line(_ text: String) -> Bool { !text.isEmpty && !text.contains { $0.isNewline } }
        let written = recipe.mod.paths + recipe.mod.logs + recipe.mod.settings
        let env = [recipe.vr.env, recipe.vr.foveationEnv ?? [:], recipe.flat.env, recipe.flat.foveationEnv ?? [:]]
        let repository = recipe.mod.repository.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard recipe.schema == schema, fileName(recipe.id), recipe.steamAppID > 0, line(recipe.name),
              fileName(recipe.executable), !recipe.builds.isEmpty, recipe.builds.allSatisfy({ UInt64($0) != nil }),
              repository.count == 2, repository.allSatisfy(ReleaseRepository.token), ReleaseRepository.token(recipe.mod.tag),
              ReleaseRepository.token(recipe.mod.version), line(recipe.mod.name), !recipe.mod.files.isEmpty,
              written.allSatisfy(fileName), Set(written.map { $0.lowercased() }).count == written.count,
              !written.contains(where: { $0.lowercased() == recipe.executable.lowercased() }),
              recipe.mod.files.allSatisfy({ $0.size > 0 && ReleaseRepository.isDigest($0.sha256) }),
              recipe.mod.dllOverrides.map(line) ?? true,
              recipe.macCopy?.isValid(files: Set(recipe.mod.files.map(\.path))) ?? true,
              env.allSatisfy({ $0.allSatisfy { line($0.value) && $0.key.wholeMatch(of: /[A-Z_][A-Z0-9_]*/) != nil } })
        else { throw ReleaseError.invalid("This game recipe is not valid.") }
        return recipe
    }

    /// The recipes in this app, by Steam app ID.
    public static let bundled: [UInt32: GameRecipe] = {
        let files = Bundle.module.urls(forResourcesWithExtension: "json", subdirectory: "GameRecipes") ?? []
        let recipes = files.compactMap { try? decode(Data(contentsOf: $0)) }
        return Dictionary(recipes.map { ($0.steamAppID, $0) }, uniquingKeysWith: { first, _ in first })
    }()
}
