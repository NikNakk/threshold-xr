import Foundation
import Testing
@testable import ThresholdCore

private final class FakeSteam: SteamClientControlling, @unchecked Sendable {
    private let lock = NSLock()
    private var running: Bool
    private var log: [String] = []
    /// Steam writes its settings as it quits.
    var onQuit: @Sendable () throws -> Void = {}
    init(running: Bool = true) { self.running = running }
    var isRunning: Bool { lock.withLock { running } }
    var events: [String] { lock.withLock { log } }
    func quit() async throws {
        try onQuit()
        lock.withLock { running = false; log.append("quit") }
    }
    func open(appID: UInt32) { lock.withLock { running = true; log.append("open \(appID)") } }
}

private let config = """
"InstallConfigStore"
{
\t"Software"
\t{
\t\t"Valve"
\t\t{
\t\t\t"Steam"
\t\t\t{
\t\t\t\t"Path"\t\t"C:\\\\x \\"quoted\\" {"
\t\t\t\t"CompatToolMapping"
\t\t\t\t{
\t\t\t\t\t"7"
\t\t\t\t\t{
\t\t\t\t\t\t"name"\t\t"notproton-26.3"
\t\t\t\t\t\t"config"\t\t""
\t\t\t\t\t\t"priority"\t\t"250"
\t\t\t\t\t}
\t\t\t\t}
\t\t\t}
\t\t}
\t}
\t"42"
\t{
\t\t"name"\t\t"elsewhere"
\t}
}

"""

private struct Fixture {
    static let steam = "Library/Application Support/Steam"
    static let support = "Library/Application Support/Threshold XR"
    let home = try! TemporaryDirectory()
    let game: SteamVersionGame

    init(platform: String = "android", libraries: Bool = false, runtime: Bool = true) throws {
        var entry: [String: Any] = ["steam_app_id": 42, "name": "Game", "platform": platform, "depot": "43", "openxr_name": "x", "tested": "yes"]
        if libraries { entry["support_libraries"] = "game" }
        game = try SteamVersionGame.decode(JSONSerialization.data(withJSONObject: ["schema": SteamVersionGame.schema, "games": [entry]])).first!
        try home.write("\(Self.steam)/config/config.vdf", config)
        if runtime { try select("one") }
    }

    func select(_ name: String, tool: Bool = true) throws {
        try home.write("\(name)/bin/threshold-run", "#!/bin/sh\n", executable: true)
        if tool {
            try home.write("\(name)/steam-tool/run", "#!/bin/sh\n# \(name)\n", executable: true)
            try home.write("\(name)/steam-tool/toolmanifest.vdf", "\"manifest\" { }")
            try home.write("\(name)/steam-tool/compatibilitytool.vdf",
                           "\"compatibilitytools\" { \"compat_tools\" { \"txr-alyx-native\" { } \"txr-android\" { } } }")
        }
        try home.write("\(Self.support)/selected-launch-stack.json", "{\"framework_runner\": \"\(home.url.path)/\(name)/bin/threshold-run\"}")
    }

    func manifest(flags: Int, depot: String) throws {
        try home.write("\(Self.steam)/steamapps/appmanifest_42.acf",
                       "\"AppState\" { \"appid\" \"42\" \"name\" \"Game\" \"StateFlags\" \"\(flags)\" \"installdir\" \"Game\" \"InstalledDepots\" { \"\(depot)\" { } } }")
    }

    var setup: SteamVersionSetup { SteamVersionSetup(game: game, home: home.url) }
    func read(_ path: String) -> String? { try? String(contentsOf: home.url.appending(path: path), encoding: .utf8) }
    var steamConfig: String { read("\(Self.steam)/config/config.vdf") ?? "" }
}

struct SteamVersionSetupTests {
    @Test func bundledListIsValid() {
        #expect(SteamVersionGame.bundled.keys.sorted() == [546_560, 617_830, 1_079_800])
        #expect(Set(SteamVersionGame.bundled.keys).isDisjoint(with: Set(GameRecipe.bundled.keys).union(RecommendedSettings.bundled.keys)),
                "a game has one kind of setup")
    }

    @Test func linuxAndAndroidVersionsNeedANewerMacOS() async throws {
        let fixture = try Fixture()
        let older = SteamVersionSetup(game: fixture.game, home: fixture.home.url, runsKosmicKrisp: false)
        #expect(older.status().problem == "It needs macOS 26 or later.")
        let steam = FakeSteam(), before = fixture.steamConfig
        await #expect(throws: ReleaseError.self) { try await older.setUp(client: steam) }
        #expect(steam.events.isEmpty && fixture.steamConfig == before)
    }

    @Test func setsUpWhileSteamIsClosedAndChangesOneEntry() async throws {
        let fixture = try Fixture()
        let steam = FakeSteam()
        // A change Steam makes as it quits must survive.
        let saved = config.replacingOccurrences(of: "elsewhere", with: "written on quit")
        let home = fixture.home
        steam.onQuit = { try home.write("\(Fixture.steam)/config/config.vdf", saved) }
        #expect(!fixture.setup.status().isSetUp)
        try await fixture.setup.setUp(client: steam)
        #expect(steam.events == ["quit", "open 42"])
        let status = fixture.setup.status()
        #expect(status.isSetUp && status.download == .notInstalled && status.problem == "Install it in Steam.")
        let entry = "\t\t\t\t\t\"42\"\n\t\t\t\t\t{\n\t\t\t\t\t\t\"name\"\t\t\"txr-android\"\n\t\t\t\t\t\t\"config\"\t\t\"\"\n\t\t\t\t\t\t\"priority\"\t\t\"250\"\n\t\t\t\t\t}\n"
        #expect(fixture.steamConfig.contains(entry))
        #expect(fixture.steamConfig.replacingOccurrences(of: entry, with: "") == saved)
        #expect(fixture.read("\(Fixture.support)/Backups/Steam/config.vdf") == saved)
        #expect(FileManager.default.isExecutableFile(atPath: home.url.appending(path: "\(Fixture.steam)/compatibilitytools.d/threshold-xr/run").path))

        // Nothing left to do: Steam is left alone.
        try await fixture.setup.setUp(client: steam)
        #expect(steam.events.count == 2)

        steam.onQuit = {}
        try await fixture.setup.remove(client: steam)
        #expect(fixture.steamConfig == saved)
        #expect(!fixture.setup.status().isChosen)
        #expect(!FileProbe.exists(home.url.appending(path: "\(Fixture.steam)/compatibilitytools.d/threshold-xr")), "no game uses the tool now")
    }

    @Test func goesBackToTheEarlierTool() async throws {
        let fixture = try Fixture()
        let before = config.replacingOccurrences(of: "\"7\"", with: "\"42\"")
        try fixture.home.write("\(Fixture.steam)/config/config.vdf", before)
        let steam = FakeSteam(running: false)
        try await fixture.setup.setUp(client: steam)
        #expect(steam.events.isEmpty, "Steam was closed, so it stays closed")
        #expect(fixture.setup.status().isChosen)
        try await fixture.setup.remove(client: steam)
        #expect(fixture.steamConfig == before)
    }

    @Test func aSteamThatWontQuitChangesNothing() async throws {
        let fixture = try Fixture()
        let steam = FakeSteam()
        steam.onQuit = { throw ReleaseError.invalid("busy") }
        await #expect(throws: ReleaseError.self) { try await fixture.setup.setUp(client: steam) }
        #expect(fixture.steamConfig == config)
        #expect(steam.isRunning)
        #expect(!FileProbe.exists(fixture.home.url.appending(path: "\(Fixture.steam)/compatibilitytools.d")))
    }

    @Test func damagedSteamSettingsAreLeftAlone() async throws {
        let fixture = try Fixture()
        for text in ["\"InstallConfigStore\" { \"Software\" ", "", "\"Other\" { }"] {
            try fixture.home.write("\(Fixture.steam)/config/config.vdf", text)
            let steam = FakeSteam()
            await #expect(throws: (any Error).self) { try await fixture.setup.setUp(client: steam) }
            #expect(fixture.steamConfig == text)
            #expect(steam.isRunning, "Steam is opened again")
        }
    }

    @Test func needsAStackThatCanRunSteamGames() async throws {
        let fixture = try Fixture(runtime: false)
        #expect(!fixture.setup.isOffered(showsUnreleased: false))
        #expect(fixture.setup.isOffered(showsUnreleased: true))
        try fixture.select("old", tool: false)
        #expect(!fixture.setup.status().isRuntimeReady)
        await #expect(throws: ReleaseError.self) { try await fixture.setup.setUp(client: FakeSteam()) }
        try fixture.select("new")
        #expect(fixture.setup.isOffered(showsUnreleased: false))
    }

    @Test func theToolFollowsTheStackButADevelopersIsLeftAlone() async throws {
        let fixture = try Fixture()
        try await fixture.setup.setUp(client: FakeSteam())
        let tool = "\(Fixture.steam)/compatibilitytools.d/threshold-xr"
        try fixture.select("two")
        try fixture.setup.refreshTool()
        #expect(fixture.read("\(tool)/run")?.contains("# two") == true)
        try fixture.home.write("\(tool)/config.json", "{\"runner\": \"\(fixture.home.url.path)/one/bin/threshold-run\"}")
        try fixture.select("three")
        try fixture.setup.refreshTool()
        #expect(fixture.read("\(tool)/run")?.contains("# two") == true)
        #expect(fixture.setup.runtime?.lastPathComponent == "one")
        #expect(fixture.setup.status().developmentRunner != nil)
    }

    @Test func downloadsSupportLibrariesBeforeClosingSteam() async throws {
        let fixture = try Fixture(platform: "linux", libraries: true)
        try fixture.home.write("one/linux/game/system-libraries.json", "{\"libraries\": {\"liba.so\": \"1\"}}")
        try fixture.home.write("one/linux/game/fetch_system_libraries.py", "import sys\nsys.exit('no network')\n")
        let steam = FakeSteam()
        await #expect { try await fixture.setup.setUp(client: steam) } throws: { $0.localizedDescription == "no network" }
        #expect(steam.events.isEmpty)
        try fixture.home.write("one/linux/game/fetch_system_libraries.py", """
        import pathlib, sys
        folder = pathlib.Path(sys.argv[sys.argv.index('--output') + 1]); folder.mkdir(parents=True); (folder / 'liba.so').write_text('x')
        """)
        try await fixture.setup.setUp(client: steam)
        #expect(fixture.setup.status().isSetUp)
        #expect(fixture.steamConfig.contains("txr-alyx-native"))
    }

    @Test func readsWhatSteamHasDownloaded() throws {
        let fixture = try Fixture()
        for (flags, depot, expected) in [(4, "43", SteamVersionSetup.Download.ready), (6, "43", .downloading), (4, "99", .otherVersion), (1026, "99", .downloading)] {
            try fixture.manifest(flags: flags, depot: depot)
            #expect(fixture.setup.status().download == expected)
        }
    }

    @Test func listsAGameSteamCannotInstallYet() throws {
        let fixture = try Fixture()
        func games() throws -> [SteamGame] { try SteamLibrary.scan(context: fixture.home.context(), recipes: [:], versions: [42: fixture.game]).games }
        #expect(try games().isEmpty, "not in the player's library")
        _ = try fixture.home.mkdir("\(Fixture.steam)/appcache")
        let packages = fixture.home.context().homeDirectory.appending(path: "\(Fixture.steam)/appcache/packageinfo.vdf")
        try SteamPackages.file([(17906, 0, [42])]).write(to: packages)
        #expect(try games().isEmpty, "a package everyone has")
        try SteamPackages.file([(10, 1, [42])]).write(to: packages)
        #expect(try games().map(\.appID) == [42], "bought, but Steam's library has not been opened")
        try FileManager.default.removeItem(at: packages)
        _ = try fixture.home.mkdir("\(Fixture.steam)/appcache/librarycache/42")
        let game = try #require(try games().first)
        #expect(!game.isInstalled && game.name == "Game")
        let target = LaunchTarget(steamGame: game)
        #expect(target.steamInstallFolder == nil && target.unavailableReasons == ["Set it up first."])
        #expect(target.url.absoluteString == "steam://rungameid/42")
        #expect(!LaunchPreflight.canLaunch(LaunchPreflight.check(target, monado: nil, alreadyRunning: false)))
    }

    @Test func listsSavesFromTheRunner() async throws {
        let fixture = try Fixture()
        try fixture.home.write("one/bin/threshold-saves", """
        #!/bin/sh
        echo "$@" >> "$HOME/calls"
        [ "$1" = icloud ] && { echo "threshold-saves: iCloud Drive is off" >&2; exit 1; }
        echo '{"icloud": false, "games": [{"id": "game", "appid": 42, "backups": [{"name": "b.zip", "time": "2026-12-25T09:18:00Z"}]}]}'
        """, executable: true)
        let saves = try #require(try await fixture.setup.saves())
        #expect(saves.backups.map(\.name) == ["b.zip"] && !saves.usesICloud)
        try await fixture.setup.restore(saves.backups[0], from: saves)
        #expect(fixture.read("calls")?.hasSuffix("restore game b.zip\n") == true)
        await #expect { try await fixture.setup.setICloud(true) } throws: { $0.localizedDescription == "iCloud Drive is off" }
    }
}

struct KeyValuesEditorTests {
    @Test func addsMissingBlocksAndHandlesOneLine() throws {
        for text in ["\"A\" { \"B\" \"1\" }", "\"A\"\n{\n\t\"B\"\t\t\"1\"\n}\n"] {
            let changed = try KeyValuesEditor.setting("5", at: ["a", "Map"], to: ["name": "say \"hi\" \\"], in: text)
            let parsed = try KeyValues.parse(changed)
            #expect(parsed["A"]?["B"]?.string == "1")
            #expect(parsed["A"]?["Map"]?["5"]?["name"]?.string == "say \"hi\" \\")
            #expect(try KeyValues.parse(KeyValuesEditor.setting("5", at: ["A", "Map"], to: nil, in: changed))["A"]?["Map"] == .object([:]))
        }
        #expect(throws: (any Error).self) { try KeyValuesEditor.setting("5", at: ["Z"], to: ["a": "b"], in: "\"A\" { }") }
    }

    /// Changes a copy of real Steam settings: THRESHOLD_STEAM_CONFIG=<file> swift test --filter realSettings
    @Test(.enabled(if: ProcessInfo.processInfo.environment["THRESHOLD_STEAM_CONFIG"] != nil))
    func realSettings() throws {
        let text = try String(contentsOfFile: ProcessInfo.processInfo.environment["THRESHOLD_STEAM_CONFIG"]!, encoding: .utf8)
        let path = ["InstallConfigStore", "Software", "Valve", "Steam", "CompatToolMapping"]
        let added = try KeyValuesEditor.setting("999999", at: path, to: ["name": "x", "config": "", "priority": "250"], in: text)
        #expect(added.utf8.count > text.utf8.count)
        #expect(try KeyValuesEditor.setting("999999", at: path, to: nil, in: added) == text)
    }
}

/// Sets up every listed game in a copy of a home folder, with Steam taken to be closed:
/// THRESHOLD_STEAM_VERSIONS_HOME=<copy> swift test --filter setsUpACopyOfAHome
@Test(.enabled(if: ProcessInfo.processInfo.environment["THRESHOLD_STEAM_VERSIONS_HOME"] != nil))
func setsUpACopyOfAHome() async throws {
    let home = URL(fileURLWithPath: ProcessInfo.processInfo.environment["THRESHOLD_STEAM_VERSIONS_HOME"]!)
    try #require(home.standardizedFileURL != FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL)
    for game in SteamVersionGame.bundled.values {
        let setup = SteamVersionSetup(game: game, home: home)
        try await setup.setUp(client: FakeSteam(running: false))
        #expect(setup.status().isSetUp)
        print(game.name, setup.status())
    }
}
