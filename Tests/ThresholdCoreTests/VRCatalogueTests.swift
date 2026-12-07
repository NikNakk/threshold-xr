import Foundation
import Testing
@testable import ThresholdCore

struct VRCatalogueTests {
    /// A small catalogue in the shape `catalogue/vrcat.py build` writes.
    static let sample = #"""
    {
      "schema": "threshold-xr/vr-catalogue-1",
      "sources": [{"id": "pcvr-mods-hub", "name": "PCVR Mods Installer Hub", "licence": "MIT", "records": 3}],
      "games": [
        {"id": "half-life-2", "name": "Half-Life 2", "editions": [{"id": "steam", "stores": {"steam": [220]}}]},
        {"id": "skyrim", "name": "The Elder Scrolls V: Skyrim", "editions": [
          {"id": "special-edition", "stores": {"steam": [489830]}, "native_vr": "no"},
          {"id": "vr", "stores": {"steam": [611670]}, "native_vr": "yes"}]},
        {"id": "steam-1091500", "name": "Cyberpunk 2077", "editions": [
          {"id": "steam", "stores": {"steam": [1091500]}},
          {"id": "gog", "stores": {"gog": ["1423049311"]}},
          {"id": "other", "stores": {"other": [{"store": "itch", "id": "cp-itch"}]}}]},
        {"id": "hub-banjo", "name": "Banjo-Kazooie", "identity": "unresolved", "editions": [{"id": "unknown", "stores": {}}]}
      ],
      "implementations": [
        {"id": "half-life-2/hl2vr", "game": "half-life-2", "name": "Half-Life 2: VR Mod", "type": "dedicated_mod",
         "distribution": {"kind": "steam-app", "steam_appid": 658920}, "xr": {"motion_controls": "yes"}},
        {"id": "half-life-2/sourcevr", "game": "half-life-2", "name": "SourceVR", "type": "engine_replacement",
         "project": {"repository": "tinsarfal/SourceVR"}, "xr": {"apis": ["openxr"], "motion_controls": "yes"},
         "txr": [{"route": "android-guest", "status": "playable", "record": "half-life-2/x", "date": "2026-11-03", "basis": "observed"},
                 {"route": "linux-guest", "status": "launches", "record": "half-life-2/y", "date": "2026-11-20", "regression": true}]},
        {"id": "skyrim/native", "game": "skyrim", "name": "Built-in VR", "type": "native", "editions": ["vr"]},
        {"id": "pcvr-mods-hub:skyrim-mod", "game": "skyrim", "name": "Skyrim VR mod list", "type": "something-new", "editions": ["vr"],
         "project": {"homepage": "javascript:alert(1)"}},
        {"id": "pcvr-mods-hub:cyberpunk-2077", "game": "steam-1091500", "name": "CP_VRPort", "type": "dedicated_mod",
         "editions": ["gog", "steam"], "project": {"homepage": "https://github.com/dariulone/cyberpunk-vr-port"},
         "maturity": "wip", "unknown_field": {"ignored": true}},
        {"id": "pcvr-mods-hub:banjo", "game": "hub-banjo", "name": "Banjo VR", "type": "other"},
        {"id": "awesome-flat2vr:bw1-vr", "game": "hub-banjo", "name": "Banjo Port", "type": "engine_replacement",
         "listing": {"source": "awesome-flat2vr", "added_by": "bot", "checked": "2026-12-01"}}
      ]
    }
    """#

    func catalogue() throws -> VRCatalogue {
        try JSONDecoder().decode(VRCatalogue.self, from: Data(Self.sample.utf8))
    }

    @Test func decodesTheFieldsTheAppShows() throws {
        let catalogue = try catalogue()
        #expect(catalogue.games.count == 4)
        let cyberpunk = catalogue.games.first { $0.id == "steam-1091500" }
        #expect(cyberpunk?.editions.first { $0.id == "gog" }?.stores["gog"] == ["1423049311"])
        #expect(cyberpunk?.editions.first { $0.id == "other" }?.stores["itch"] == ["cp-itch"], "other-store IDs are keyed by their store")
        #expect(catalogue.games.first { $0.id == "hub-banjo" }?.isResolved == false)
        let byID = Dictionary(uniqueKeysWithValues: catalogue.implementations.map { ($0.id, $0) })
        #expect(byID["pcvr-mods-hub:skyrim-mod"]?.type == .other, "an unknown type is shown as Other")
        #expect(byID["half-life-2/hl2vr"]?.distribution?.steamAppID == 658920)
        #expect(byID["pcvr-mods-hub:cyberpunk-2077"]?.isWorkInProgress == true)
        #expect(byID["awesome-flat2vr:bw1-vr"]?.listing == .init(source: "awesome-flat2vr", addedBy: "bot", checked: "2026-12-01"))
        #expect(byID["half-life-2/hl2vr"]?.listing == nil)
    }

    @Test func statusIsTheBestResultAndRegressionsShow() throws {
        let sourceVR = try catalogue().implementations.first { $0.id == "half-life-2/sourcevr" }
        #expect(sourceVR?.bestStatus == .playable)
        #expect(sourceVR?.hasRegression == true)
        #expect(try catalogue().implementations.first { $0.id == "half-life-2/hl2vr" }?.bestStatus == .untested)
        #expect(VRCatalogue.Status.verified > .playable && VRCatalogue.Status.launches > .blocked)
    }

    @Test func offersOnlyHTTPSAndGitHubLinks() throws {
        let byID = Dictionary(uniqueKeysWithValues: try catalogue().implementations.map { ($0.id, $0) })
        #expect(byID["half-life-2/sourcevr"]?.link?.absoluteString == "https://github.com/tinsarfal/SourceVR")
        #expect(byID["pcvr-mods-hub:cyberpunk-2077"]?.link?.absoluteString == "https://github.com/dariulone/cyberpunk-vr-port")
        #expect(byID["pcvr-mods-hub:skyrim-mod"]?.link == nil, "a javascript: link is not offered")
    }

    @Test func rejectsAnotherSchema() {
        let other = Self.sample.replacingOccurrences(of: "vr-catalogue-1", with: "vr-catalogue-2")
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(VRCatalogue.self, from: Data(other.utf8)) }
    }

    @Test func listsTestedAndBuiltInRoutesFirst() throws {
        let routes = try catalogue().implementationsByGame()
        #expect(routes["half-life-2"]?.map(\.id) == ["half-life-2/sourcevr", "half-life-2/hl2vr"])
        #expect(routes["skyrim"]?.first?.id == "skyrim/native")
    }

    @Test func matchesSteamGOGAndOtherStores() throws {
        let matches = try catalogue().matches([
            OwnedGame(store: "steam", id: "220"),
            OwnedGame(store: "gog", id: "1423049311", name: "Cyberpunk 2077"),
            OwnedGame(store: "steam", id: "10"),
        ])
        #expect(matches.map(\.game.id) == ["steam-1091500", "half-life-2"], "sorted by name")
        #expect(matches[0].implementations.map(\.id) == ["pcvr-mods-hub:cyberpunk-2077"])
        #expect(matches[0].owned.map(\.store) == ["gog"])
        #expect(matches[1].bestStatus == .playable)
        let itch = try catalogue().matches([OwnedGame(store: "itch", id: "cp-itch")])
        #expect(itch.first?.game.id == "steam-1091500")
        #expect(itch.first?.otherEditions.map(\.id) == ["pcvr-mods-hub:cyberpunk-2077"], "the mod lists GOG and Steam only")
    }

    @Test func separatesRoutesForAnotherEdition() throws {
        let special = try catalogue().matches([OwnedGame(store: "steam", id: "489830")])
        #expect(special.first?.implementations.isEmpty == true)
        #expect(special.first?.otherEditions.map(\.id).sorted() == ["pcvr-mods-hub:skyrim-mod", "skyrim/native"])
        let vr = try catalogue().matches([OwnedGame(store: "steam", id: "611670")])
        #expect(vr.first?.implementations.count == 2)
        #expect(vr.first?.otherEditions.isEmpty == true)
    }

    @Test func aConversionAppMatchesItsGame() throws {
        let matches = try catalogue().matches([OwnedGame(store: "steam", id: "658920")])
        #expect(matches.first?.game.id == "half-life-2")
        #expect(matches.first?.implementations.count == 2)
    }

    @Test func importsSteamAndStoreNeutralListsWithoutAccountDetails() throws {
        let home = try TemporaryDirectory()
        let context = home.context()
        let steam = try home.write("steam.json", #"""
        {"steamid64": "76561190000000000", "retrieved_at_utc": "2026-12-07T00:00:00Z", "game_count": 3,
         "games": [{"appid": 753640, "name": "Outer Wilds"}, {"appid": 753640}, {"appid": true}, {"name": "no id"}]}
        """#)
        let games = try GameLibrary.importList(from: steam, context: context)
        #expect(games == [OwnedGame(store: "steam", id: "753640", name: "Outer Wilds")])
        let saved = try String(contentsOf: GameLibrary.importedURL(context: context), encoding: .utf8)
        #expect(!saved.contains("76561190000000000") && !saved.contains("retrieved_at_utc"))
        #expect(saved.contains(GameLibrary.schema))
        #expect(GameLibrary.imported(context: context) == games)

        let generic = try home.write("gog.json", #"""
        {"schema": "threshold-xr/game-library-1", "games": [{"store": "gog", "id": "1423049311"}, {"store": "epic", "id": 42}]}
        """#)
        #expect(try GameLibrary.importList(from: generic, context: context).map(\.id) == ["1423049311", "42"])

        try GameLibrary.forgetImported(context: context)
        #expect(GameLibrary.imported(context: context).isEmpty)
    }

    @Test func refusesFilesThatAreNotGameLists() throws {
        #expect(throws: GameLibrary.ImportError.self) { try GameLibrary.parse(Data(#"{"apps": []}"#.utf8)) }
        #expect(throws: GameLibrary.ImportError.self) { try GameLibrary.parse(Data(#"{"games": []}"#.utf8)) }
        #expect(throws: GameLibrary.ImportError.self) {
            try GameLibrary.parse(Data(#"{"schema": "something-else", "games": [{"store": "gog", "id": "1"}]}"#.utf8))
        }
    }

    @Test func installedSteamGamesIncludeFlatGames() throws {
        let home = try TemporaryDirectory()
        let steamapps = "Library/Application Support/Steam/steamapps"
        try home.write("\(steamapps)/appmanifest_220.acf", manifest(220, "Half-Life 2", "Half-Life 2"))
        _ = try home.mkdir("\(steamapps)/common/Half-Life 2")
        try home.write("\(steamapps)/appmanifest_400.acf", manifest(400, "Portal", "Portal", flags: 2))
        _ = try home.mkdir("\(steamapps)/common/Portal")
        #expect(GameLibrary.installedSteamGames(context: home.context()) == [OwnedGame(store: "steam", id: "220", name: "Half-Life 2")])
    }

    @Test func readsSteamsLibraryOnThisMacWithoutSigningIn() throws {
        let home = try TemporaryDirectory()
        let steam = "Library/Application Support/Steam"
        for appID in ["220", "400", "228980", "0", "not-an-app"] {
            _ = try home.mkdir("\(steam)/appcache/librarycache/\(appID)")
        }
        try home.write("\(steam)/appcache/librarycache/assetcache.vdf", "")
        try home.write("\(steam)/userdata/12345/config/localconfig.vdf", """
        "UserLocalConfigStore"
        {
        \t"Software" { "Valve" { "Steam" { "apps" { "620" { "LastPlayed" "1" } "220" { } } } } }
        }
        """)
        try home.write("\(steam)/userdata/67890/config/localconfig.vdf", "not keyvalues {")
        try home.write("\(steam)/steamapps/appmanifest_70.acf", manifest(70, "Half-Life", "Half-Life"))
        _ = try home.mkdir("\(steam)/steamapps/common/Half-Life")

        let apps = SteamLibrary.libraryApps(context: home.context())
        #expect(apps.map(\.appID) == [70, 220, 400, 620], "tools, app 0 and other folders are left out")
        #expect(apps.first?.name == "Half-Life", "an installed app keeps its manifest name without app info")
        #expect(GameLibrary.steamLibraryGames(context: home.context()).map(\.id) == ["70", "220", "400", "620"])
    }

    @Test func aGameFromSeveralListsIsListedOnce() throws {
        let matches = try catalogue().matches([
            OwnedGame(store: "steam", id: "220", name: "Half-Life 2"),
            OwnedGame(store: "steam", id: "220"),
            OwnedGame(store: "steam", id: "658920"),
        ])
        #expect(matches.count == 1)
        #expect(matches.first?.owned.map(\.id) == ["220", "658920"])
    }

    @Test func findsTheCatalogueFromTheEnvironment() throws {
        let home = try TemporaryDirectory()
        let context = home.context(environment: ["THRESHOLD_VR_CATALOGUE": "~/catalogue.json"])
        #expect(VRCatalogueUpdate.source(context: context)?.url == home.url.appending(path: "catalogue.json"))
    }

    /// The catalogue in the repository decodes, so a schema change there cannot leave the app unable to read it.
    @Test func decodesTheRepositoryCatalogue() throws {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "catalogue/catalogue.json")
        let catalogue = try VRCatalogue.load(url)
        #expect(catalogue.games.count > 100)
        #expect(catalogue.implementations.contains { $0.id == "half-life-alyx/native" && $0.bestStatus >= .playable })
        let alyx = catalogue.matches([OwnedGame(store: "steam", id: "546560")])
        #expect(alyx.first?.game.id == "half-life-alyx")
    }

    private func manifest(_ appID: UInt32, _ name: String, _ dir: String, flags: Int = 4) -> String {
        """
        "AppState"
        {
        \t"appid"\t\t"\(appID)"
        \t"name"\t\t"\(name)"
        \t"StateFlags"\t\t"\(flags)"
        \t"installdir"\t\t"\(dir)"
        }
        """
    }
}
