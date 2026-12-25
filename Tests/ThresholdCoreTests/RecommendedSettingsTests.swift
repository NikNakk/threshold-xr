import Foundation
import Testing
@testable import ThresholdCore

/// Steam, NotProton and the Threshold XR plugin in a temporary home.
private struct Fixture {
    static let steam = "Library/Application Support/Steam"
    static let support = "Library/Application Support/notproton"
    let home = try! TemporaryDirectory()
    static let earth = RecommendedSettings.bundled[348_250]!

    init() throws {
        try home.write("\(Self.support)/tools", "tool-a\t27\tfex\ntool-b\t26\trosetta\n")
        for tool in ["tool-a", "tool-b"] {
            try home.write("\(Self.steam)/compatibilitytools.d/\(tool)/run", """
            np_feat_defaults_read
            app_id="$STEAM_COMPAT_APP_ID"
            [ x ] || np_feat_pick_variants
            """, executable: true)
        }
        try home.write("\(Self.steam)/compatibilitytools.d/tool-b/compatibilitytool.vdf",
                       "\"compatibilitytools\" { \"compat_tools\" { \"tool-b\" { \"display_name\" \"CrossOver B\" } } }")
        try home.write("\(Self.support)/variants/threshold-xr.conf", "[threshold-xr-bridge]\n[threshold-xr-earth-vr-wininet]\n")
        try writePlugin()
    }

    func writePlugin(_ folder: String = "/one", options: [String] = ["OPENVR", "FOVEATION", "FOVEATION_FRAMES", "VULKAN", "OPENGL", "UEVR"]) throws {
        let depends = ["FOVEATION_FRAMES": "_FOVEATION", "OPENGL": "_VULKAN"]
        var text = """
        [NOTPROTON_THRESHOLD_XR]
        variants = threshold-xr-bridge
        requires = \(folder)/wineopenxr64.json
        stage = \(folder)
        prelaunch = \(folder)/register.sh
        env = XR_RUNTIME_JSON=x
        tools = tool-a
        tools = tool-b

        [NOTPROTON_ENV_XRT_ASW]
        type = choice
        depends = NOTPROTON_THRESHOLD_XR

        """
        for option in options {
            text += "\n[NOTPROTON_THRESHOLD_XR_\(option)]\nlabel = \(option)\ndepends = NOTPROTON_THRESHOLD_XR\(depends[option] ?? "")\n"
            text += "env = SHARED=\(option)\nenv = \(option)_SET=1\ntools = tool-b\n" + (option == "OPENGL" ? "overrides = opengl32=n,b\n" : "tools = tool-a\n")
        }
        try home.write("\(Self.support)/plugins/threshold-xr.conf", text)
    }

    func settings(_ game: RecommendedSettings.Game = earth) -> RecommendedSettings { RecommendedSettings(game: game, home: home.url) }
    func read(_ path: String) -> String? { try? String(contentsOf: home.url.appending(path: path), encoding: .utf8) }
    var defaults: String? { read("\(Self.support)/plugin-defaults") }
    var rows: [NotProtonGameRows.Section] { NotProtonGameRows.Section.parse(read("\(Self.support)/plugins/threshold-xr-games.conf") ?? "") }

    func launchOptions(_ options: String) throws {
        try home.write("\(Self.steam)/config/loginusers.vdf", "\"users\" { \"76561197960265729\" { \"MostRecent\" \"1\" } }")
        try home.write("\(Self.steam)/userdata/1/config/localconfig.vdf", """
        "UserLocalConfigStore" { "Software" { "Valve" { "Steam" { "apps" { "348250" { "LaunchOptions" "\(options)" } } } } } }
        """)
    }

    func chooseTool(_ tool: String) throws {
        try home.write("\(Self.steam)/config/config.vdf", """
        "InstallConfigStore" { "Software" { "Valve" { "Steam" { "CompatToolMapping" { "348250" { "name" "\(tool)" } } } } } }
        """)
    }
}

struct RecommendedSettingsTests {
    @Test func bundledListIsValid() throws {
        let file = try #require(Bundle.module.url(forResource: "vr-games", withExtension: "json", subdirectory: "VRGames"))
        #expect(try RecommendedSettings.decode(Data(contentsOf: file)).count == RecommendedSettings.bundled.count)
        #expect(RecommendedSettings.bundled.values.filter { !$0.isTrial }.map(\.steamAppID).sorted() == [348_250, 658_920])
        #expect(Set(RecommendedSettings.bundled.keys).isDisjoint(with: GameRecipe.bundled.keys), "a game has one kind of setup")
    }

    @Test func turnsOnEveryOptionTheGameNeeds() throws {
        let fixture = try Fixture()
        try fixture.chooseTool("tool-b")
        #expect(try fixture.settings().settle() == .inUse(note: nil))
        let base = "NOTPROTON_TXR_GAME_348250"
        // The plugin's order, so OpenGL's shared variables still replace foveation's.
        let keys = [base, "\(base)_OPENVR", "\(base)_FOVEATION", "\(base)_VULKAN", "\(base)_OPENGL"]
        #expect(fixture.rows.map(\.key) == keys)
        #expect(fixture.defaults == keys.map { "windows \($0)\n" }.joined())
        let rows = Dictionary(uniqueKeysWithValues: fixture.rows.map { ($0.key, $0) })
        #expect(rows.values.allSatisfy { $0.values("apps") == ["348250"] && $0.values("tools") == ["tool-b"] }, "a tool must suit every option")
        #expect(rows[base]?.values("variants") == ["threshold-xr-bridge", "threshold-xr-earth-vr-wininet"])
        #expect(rows[base]?.values("env") == ["XR_RUNTIME_JSON=x", "CX_GRAPHICS_BACKEND=dxmt"])
        #expect(rows[base]?.values("prelaunch") == ["/one/register.sh"])
        #expect(rows["\(base)_OPENVR"]?.values("depends") == [base])
        #expect(rows["\(base)_OPENGL"]?.values("depends") == ["\(base)_VULKAN"])
        #expect(rows["\(base)_OPENGL"]?.values("overrides") == ["opengl32=n,b"])

        try fixture.writePlugin("/two")
        #expect(RecommendedSettings.settleAll(context: fixture.home.context(), games: [348_250: Fixture.earth]) == [])
        #expect(fixture.rows.first?.values("stage") == ["/two"])
    }

    @Test func vulkanAndOpenGLGamesNeedANewerMacOS() throws {
        let fixture = try Fixture()
        try fixture.chooseTool("tool-b")
        _ = try fixture.settings().settle()
        let older = RecommendedSettings(game: Fixture.earth, home: fixture.home.url, runsKosmicKrisp: false)
        #expect(older.needsNewerMacOS && !fixture.settings().needsNewerMacOS)
        #expect(try older.settle() == .unavailable("It needs macOS 26 or later."))
        #expect(fixture.rows.isEmpty, "Steam's Play button does not try either")
        // The player's own settings may use DirectX.
        try older.choose(isOn: false)
        #expect(!older.needsNewerMacOS)
        let needing = RecommendedSettings.bundled.values.filter(\.needsKosmicKrisp).map(\.steamAppID).sorted()
        #expect(needing == [348_250, 552_440, 658_920])
    }

    @Test func playersChoicesWin() throws {
        let fixture = try Fixture()
        try fixture.chooseTool("tool-b")
        let other = "windows NOTPROTON_OTHER\nmacos NOTPROTON_HUD\nwindows NOTPROTON_TXR_GAME_3482501\n"
        try fixture.home.write("\(Fixture.support)/plugin-defaults", other)
        let settings = fixture.settings()

        try fixture.launchOptions("NOTPROTON_THRESHOLD_XR=1 %command%")
        #expect(try settings.settle() == .ownLaunchOptions)
        #expect(fixture.defaults == other && fixture.rows.isEmpty)

        // One variable of their own only replaces that one.
        try fixture.launchOptions("NOTPROTON_ENV_SHARED=mine %command% -x=1")
        #expect(try settings.settle() == .inUse(note: nil))
        #expect(!fixture.rows.flatMap { $0.values("env") }.contains { $0.hasPrefix("SHARED=") })
        #expect(fixture.rows.count == 5)

        try settings.choose(foveation: false)
        #expect(!fixture.rows.contains { $0.key.contains("FOVEATION") } && fixture.rows.count == 4)
        try settings.choose(isOn: false)
        #expect(settings.status() == .off && fixture.defaults == other && fixture.rows.isEmpty)
        #expect(try settings.choice().foveation == false)
        try settings.choose(isOn: true)
        #expect(fixture.rows.count == 4)

        try fixture.home.write("\(Fixture.support)/game-settings/348250.conf", "# notproton-game-settings-1\nNOTPROTON_THRESHOLD_XR=1\n")
        #expect(try settings.settle() == .ownPreset)
        #expect(fixture.defaults == other && fixture.rows.isEmpty)
    }

    @Test func saysWhatIsMissing() throws {
        let fixture = try Fixture()
        let settings = fixture.settings()
        // Steam hasn't recorded a tool, and only one of the two can run it.
        #expect(try settings.settle().attention?.contains("CrossOver B") == true)
        #expect(fixture.rows.count == 5)
        try fixture.chooseTool("tool-a")
        #expect(try settings.settle().attention?.contains("Choose CrossOver B") == true)
        #expect(fixture.rows.isEmpty && fixture.defaults == nil)

        try fixture.chooseTool("tool-b")
        try fixture.writePlugin(options: ["OPENVR"])
        #expect(try settings.settle().attention?.contains("newer Threshold XR stack") == true)
        try fixture.writePlugin()
        try fixture.home.write("\(Fixture.support)/variants/threshold-xr.conf", "[threshold-xr-bridge]\n")
        #expect(try settings.settle().attention?.contains("newer Threshold XR stack") == true)
        try fixture.home.write("\(Fixture.steam)/compatibilitytools.d/tool-b/run", "old")
        #expect(try settings.settle().attention?.contains("Update NotProton") == true)
        try fixture.home.write("\(Fixture.support)/plugins/threshold-xr.conf", "")
        #expect(try settings.settle().attention?.contains("Windows support") == true)
        #expect(fixture.rows.isEmpty && fixture.defaults == nil)
    }

    @Test func gamesUpdatedTogetherKeepEachOthersEntries() async throws {
        let fixture = try Fixture()
        let games = (1...40).map { id in var game = Fixture.earth; game.steamAppID = UInt32(id); return fixture.settings(game) }
        await withTaskGroup(of: Void.self) { group in
            for game in games { group.addTask { _ = try? game.choose(foveation: false) } }
        }
        #expect(fixture.rows.count == 160)
        #expect(fixture.defaults?.split(separator: "\n").count == 160)
        #expect(try games.allSatisfy { try $0.choice().foveation == false })
    }

    @Test func trialGamesStayOffUntilTurnedOn() throws {
        let fixture = try Fixture()
        let settings = fixture.settings(try #require(RecommendedSettings.bundled[3_962_020]))
        #expect(settings.game.isTrial && settings.status() == .off)
        #expect(!settings.isOffered(showsUnreleased: false) && settings.isOffered(showsUnreleased: true))
        #expect(try settings.settle() == .off)
        #expect(fixture.rows.isEmpty && fixture.defaults == nil)
        try settings.choose(isOn: true)
        #expect(settings.isOffered(showsUnreleased: false))
        #expect(fixture.rows.count == 3)

        // It starts with its own OpenXR choice, not the SteamVR one.
        var game = SteamGame(appID: 3_962_020, name: "EXD", installFolder: fixture.home.url, hasVRLaunch: true)
        #expect(SteamLauncher.url(for: game).absoluteString == "steam://launch/3962020/VR")
        game.recommended = settings
        #expect(SteamLauncher.url(for: game).absoluteString == "steam://launch/3962020/openxr")
    }

    @Test func gameSettingsFileIsGivenBackUnchanged() throws {
        let fixture = try Fixture()
        let settings = fixture.settings(try #require(RecommendedSettings.bundled[552_440]))
        let folder = "\(Fixture.steam)/steamapps/common/Talos", path = "\(folder)/UserCfg.lua"
        // Not UTF-8, with Windows line endings and no final one.
        let original = Data([0x2D, 0x2D, 0x20, 0xE9, 0x0D, 0x0A]) + Data("gfx_strAPI = \"Direct3D11\"".utf8)
        try fixture.home.write("\(folder)/game", "")
        let file = fixture.home.url.appending(path: path)
        try original.write(to: file)
        try settings.choose(isOn: true)
        #expect(try Data(contentsOf: file) == original, "a game that isn't installed is left alone")

        try fixture.home.write("\(Fixture.steam)/steamapps/appmanifest_552440.acf",
                               "\"AppState\" { \"appid\" \"552440\" \"name\" \"Talos\" \"StateFlags\" \"4\" \"installdir\" \"Talos\" }")
        try settings.settle()
        let written = try Data(contentsOf: file)
        let text = try #require(String(data: written, encoding: .isoLatin1))
        #expect(text.hasPrefix("--") && text.contains("\ngfx_strAPI = \"Vulkan\";\n"))
        #expect(written.suffix(original.count) == original, "the player's own lines come last, so they win")
        try settings.settle()
        #expect(try Data(contentsOf: file) == written, "applied once")
        try settings.choose(isOn: false)
        #expect(try Data(contentsOf: file) == original)

        try FileManager.default.removeItem(at: file)
        try settings.choose(isOn: true)
        #expect(fixture.read(path)?.contains("Vulkan") == true)
        try settings.choose(isOn: false)
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    @Test func leavesFilesItDoesNotOwnAlone() throws {
        let fixture = try Fixture()
        let path = "\(Fixture.support)/plugins/threshold-xr-games.conf"
        try fixture.home.write(path, "# someone else's\n[NOTPROTON_X]\n")
        #expect(throws: (any Error).self) { try fixture.settings().settle() }
        #expect(fixture.defaults == nil)
        try fixture.launchOptions("NOTPROTON_THRESHOLD_XR=1 %command%")
        #expect(try fixture.settings().settle() == .ownLaunchOptions)
        #expect(fixture.read(path) == "# someone else's\n[NOTPROTON_X]\n")
    }

    /// Writes the entries into a copy of a home folder, to try them with NotProton's own rules.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["THRESHOLD_VR_GAMES_HOME"] != nil))
    func writesEntriesIntoACopy() throws {
        let home = URL(fileURLWithPath: ProcessInfo.processInfo.environment["THRESHOLD_VR_GAMES_HOME"]!)
        for game in RecommendedSettings.bundled.values {
            let settings = RecommendedSettings(game: game, home: home)
            try settings.choose(isOn: true)
            print(game.name, settings.status())
        }
    }
}
