import Foundation
import Testing
@testable import ThresholdCore

/// Serves a mod's files from memory and counts the downloads.
private final class ModDownloader: ReleaseDownloading, @unchecked Sendable {
    let files: [String: String]
    private let lock = NSLock()
    private var urls: [String] = []
    init(_ files: [String: String]) { self.files = files }
    var requested: [String] { lock.withLock { urls } }
    func download(_ url: URL, to destination: URL, maximumSize: Int64) async throws {
        lock.withLock { urls.append(url.absoluteString) }
        guard let text = files[url.lastPathComponent] else { throw ReleaseError.invalid("not published") }
        try Data(text.utf8).write(to: destination)
    }
}

/// A Steam library with one game, NotProton and the Threshold XR plugin, in a temporary home.
private struct GameFixture {
    let home = try! TemporaryDirectory()
    let mod = ["winhttp.dll": "proxy 1", "Mod.dll": "mod 1"]
    static let steam = "Library/Application Support/Steam"
    static let support = "Library/Application Support/notproton"
    var game: String { "\(Self.steam)/steamapps/common/Game" }

    init(build: String = "100", runScript: String? = nil, plugin: Bool = true) throws {
        try home.write("\(game)/Game.exe", "the game")
        try home.write("\(Self.steam)/steamapps/appmanifest_42.acf",
                       "\"AppState\" { \"appid\" \"42\" \"name\" \"Game\" \"StateFlags\" \"4\" \"installdir\" \"Game\" \"buildid\" \"\(build)\" }")
        try home.write("\(Self.support)/tools", "notproton-x\t27.0\tfex")
        try home.write("\(Self.steam)/compatibilitytools.d/notproton-x/run", runScript ?? """
        np_feat_defaults_read
        app_id="$STEAM_COMPAT_APP_ID"
        [ x ] || np_feat_pick_variants
        """, executable: true)
        if plugin { try writePlugin("one") }
    }

    func writePlugin(_ name: String) throws {
        let stage = try home.write("composition-\(name)/stage/openxr_loader.dll", "\0OpenXR-Loader\0\(name)\0").deletingLastPathComponent().path
        try home.write("\(Self.support)/plugins/threshold-xr.conf", """
        # Generated

        [NOTPROTON_THRESHOLD_XR]
        label = OpenXR (Threshold XR)
        variants = threshold-xr-bridge
        variants = threshold-xr-dxmt
        requires = \(stage)/wineopenxr64.json
        stage = \(stage)
        env = XR_RUNTIME_JSON=C:\\windows\\system32\\wineopenxr64.json
        tools = notproton-x

        [NOTPROTON_THRESHOLD_XR_OPENVR]
        depends = NOTPROTON_THRESHOLD_XR
        env = VR_OVERRIDE=Z:\\x
        """)
    }

    func recipe(version: String = "1.0", files: [String: String]? = nil, builds: [String] = ["100"]) throws -> GameRecipe {
        let list = (files ?? mod).sorted { $0.key < $1.key }.map { name, text in
            ["path": name, "size": text.utf8.count, "sha256": ReleaseRepository.digest(Data(text.utf8))] as [String: Any]
        }
        return try GameRecipe.decode(JSONSerialization.data(withJSONObject: [
            "schema": GameRecipe.schema, "id": "game", "name": "Game", "steam_app_id": 42, "executable": "Game.exe", "builds": builds,
            "mod": ["name": "Mod", "version": version, "repository": "NikNakk/Mod", "tag": "v\(version)", "files": list,
                    "openxr_loader": "openxr_loader.dll", "logs": ["Mod.log"], "settings": ["Mod.ini"], "dll_overrides": "winhttp=n,b"],
            "vr": ["env": ["CX_GRAPHICS_BACKEND": "dxmt", "XRT_ASW": "off", "THRESHOLD_XR_MODE": "vr"], "foveation_env": ["MWXR_GAZE_FOVEATION": "0.25,12,27"]],
            "flat": ["env": ["CX_GRAPHICS_BACKEND": "dxmt", "THRESHOLD_XR_MODE": "flat"]],
        ] as [String: Any]))
    }

    func setup(_ recipe: GameRecipe? = nil) throws -> GameSetup {
        GameSetup(recipe: try recipe ?? self.recipe(), installFolder: home.url.appending(path: game), home: home.url)
    }

    func read(_ path: String) -> String? { try? String(contentsOf: home.url.appending(path: path), encoding: .utf8) }
    var gameFiles: [String] { (try? FileManager.default.contentsOfDirectory(atPath: home.url.appending(path: game).path))?.sorted() ?? [] }
    var defaults: String? { read("\(Self.support)/plugin-defaults") }
    var rows: [NotProtonGameRows.Section] {
        NotProtonGameRows.Section.parse(read("\(Self.support)/plugins/threshold-xr-games.conf") ?? "")
    }
    func row(_ mode: GamePlayMode) -> NotProtonGameRows.Section? { rows.first { $0.key == NotProtonGameRows.key(mode, appID: 42) } }

    func launchOptions(_ options: String) throws {
        try home.write("\(Self.steam)/config/loginusers.vdf", "\"users\" { \"76561197960265729\" { \"MostRecent\" \"1\" } }")
        try home.write("\(Self.steam)/userdata/1/config/localconfig.vdf", """
        "UserLocalConfigStore" { "Software" { "Valve" { "Steam" { "apps" { "42" { "LaunchOptions" "\(options)" } } } } } }
        """)
    }
}

struct GameSetupTests {
    @Test func bundledRecipesAreValid() throws {
        let files = try #require(Bundle.module.urls(forResourcesWithExtension: "json", subdirectory: "GameRecipes"))
        #expect(!files.isEmpty && GameRecipe.bundled.count == files.count)
        let viewfinder = try #require(GameRecipe.bundled[1_382_070])
        #expect(viewfinder.mod.name == "Stereograph")
        let plugin = NotProtonGameRows.Section(key: "NOTPROTON_THRESHOLD_XR", lines: (1...4).map { "env = BASE_\($0)=1" })
        for recipe in GameRecipe.bundled.values {
            _ = try NotProtonGameRows.sections(for: recipe, plugin: plugin, foveation: true, loadsMod: true, playerOptions: [])
        }
    }

    @Test func recipesCannotNamePathsOutsideTheGame() throws {
        let fixture = try GameFixture()
        for name in ["../winhttp.dll", "sub/winhttp.dll", ".hidden", "Game.exe"] {
            #expect(throws: (any Error).self, "\(name)") { try fixture.recipe(files: [name: "x"]) }
        }
    }

    @Test func installsPlaysFlatFromSteamAndRemovesCleanly() async throws {
        let fixture = try GameFixture()
        let setup = try fixture.setup()
        let downloader = ModDownloader(fixture.mod)
        #expect(try setup.status().mod == .notInstalled)
        #expect(try setup.status().vrProblem != nil)
        try await setup.install(downloader: downloader)
        #expect(fixture.gameFiles == ["Game.exe", "Mod.dll", "openxr_loader.dll", "winhttp.dll"])
        #expect(downloader.requested.contains("https://github.com/NikNakk/Mod/releases/download/v1.0/winhttp.dll"))
        let status = try setup.status()
        #expect(status.mod == .installed && status.vrProblem == nil)
        #expect(fixture.defaults == "windows NOTPROTON_TXR_FLAT_42\n")

        let vr = try #require(fixture.row(.vr)), flat = try #require(fixture.row(.flat))
        #expect(vr.values("apps") == ["42"] && vr.values("tools") == ["notproton-x"])
        #expect(vr.values("variants") == ["threshold-xr-bridge", "threshold-xr-dxmt"])
        #expect(vr.values("overrides") == ["winhttp=n,b"])
        #expect(vr.values("env") == ["XR_RUNTIME_JSON=C:\\windows\\system32\\wineopenxr64.json", "CX_GRAPHICS_BACKEND=dxmt",
                                     "MWXR_GAZE_FOVEATION=0.25,12,27", "THRESHOLD_XR_MODE=vr", "XRT_ASW=off"])
        #expect(flat.values("env") == ["CX_GRAPHICS_BACKEND=dxmt", "THRESHOLD_XR_MODE=flat"])
        #expect(flat.values("variants").isEmpty && flat.values("stage").isEmpty)

        try fixture.home.write("\(fixture.game)/Mod.log", "log")
        try fixture.home.write("\(fixture.game)/Mod.ini", "settings")
        try setup.remove()
        #expect(fixture.gameFiles == ["Game.exe", "Mod.ini"])
        #expect(fixture.defaults == nil && fixture.rows.isEmpty)
        #expect(try setup.status().mod == .notInstalled)
        try await setup.install(downloader: downloader)
        #expect(downloader.requested.count == 2, "a checked download is reused")
    }

    @Test func playingInVRIsForOneStart() async throws {
        let fixture = try GameFixture()
        let setup = try fixture.setup()
        try await setup.install(downloader: ModDownloader(fixture.mod))
        try setup.prepare(.vr)
        #expect(fixture.defaults == "windows NOTPROTON_TXR_GAME_42\n")
        try setup.settle()
        #expect(fixture.defaults == "windows NOTPROTON_TXR_FLAT_42\n")
        try setup.choose(steamPlay: .vr, foveation: false)
        #expect(fixture.defaults == "windows NOTPROTON_TXR_GAME_42\n")
        #expect(fixture.row(.vr)?.values("env").contains { $0.hasPrefix("MWXR_GAZE") } == false)
        try setup.prepare(.flat)
        #expect(fixture.defaults == "windows NOTPROTON_TXR_FLAT_42\n")
        // The app quit before it could put this back.
        #expect(GameSetup.settleAll(context: fixture.home.context(), recipes: [42: setup.recipe]) == [])
        #expect(fixture.defaults == "windows NOTPROTON_TXR_GAME_42\n")
    }

    @Test func keepsOtherEntriesAndThePlayersOwnSettings() async throws {
        let fixture = try GameFixture()
        try fixture.home.write("\(GameFixture.support)/plugin-defaults", "windows NOTPROTON_OTHER\nmacos NOTPROTON_HUD\n")
        try fixture.home.write("\(GameFixture.support)/plugins/threshold-xr-games.conf",
                               "\(NotProtonGameRows.marker) (test)\n\n[NOTPROTON_TXR_GAME_7]\napps = 7\n")
        try fixture.launchOptions("NOTPROTON_ENV_XRT_ASW=auto CX_GRAPHICS_BACKEND=dxvk %command% XRT=1")
        let setup = try fixture.setup()
        try await setup.install(downloader: ModDownloader(fixture.mod))
        #expect(fixture.defaults == "windows NOTPROTON_OTHER\nmacos NOTPROTON_HUD\nwindows NOTPROTON_TXR_FLAT_42\n")
        let env = try #require(fixture.row(.vr)?.values("env").map { $0.split(separator: "=")[0] })
        #expect(!env.contains("XRT_ASW") && !env.contains("CX_GRAPHICS_BACKEND") && env.contains("THRESHOLD_XR_MODE"))
        try setup.remove()
        #expect(fixture.defaults == "windows NOTPROTON_OTHER\nmacos NOTPROTON_HUD\n")
        #expect(fixture.rows.map(\.key) == ["NOTPROTON_TXR_GAME_7"])
        try fixture.launchOptions("NOTPROTON_TXR_GAME_42=0 %command%")
        try await setup.install(downloader: ModDownloader(fixture.mod))
        #expect(throws: LaunchError.self) { try setup.prepare(.vr) }
        try setup.prepare(.flat)
    }

    @Test func neverReplacesAnotherModsFiles() async throws {
        let fixture = try GameFixture()
        try fixture.home.write("\(fixture.game)/winhttp.dll", "another mod")
        let setup = try fixture.setup()
        #expect(try setup.status().mod == .blocked(["winhttp.dll"]))
        await #expect(throws: (any Error).self) { try await setup.install(downloader: ModDownloader(fixture.mod)) }
        try setup.remove()
        #expect(fixture.gameFiles == ["Game.exe", "winhttp.dll"] && fixture.read("\(fixture.game)/winhttp.dll") == "another mod")
        #expect(fixture.defaults == nil)
    }

    @Test func recognisesTheSameModInstalledByHand() async throws {
        let fixture = try GameFixture()
        for (name, text) in fixture.mod { try fixture.home.write("\(fixture.game)/\(name)", text) }
        let setup = try fixture.setup()
        #expect(try setup.status().mod == .needsRepair(["openxr_loader.dll"]))
        try fixture.home.write("\(fixture.game)/openxr_loader.dll", "\0OpenXR-Loader\0other build\0")
        #expect(try setup.status().mod == .installed)
        try setup.prepare(.vr)
        try setup.remove()
        #expect(fixture.gameFiles == ["Game.exe"])
    }

    @Test func repairsAndUpdates() async throws {
        let fixture = try GameFixture()
        let setup = try fixture.setup()
        try await setup.install(downloader: ModDownloader(fixture.mod))
        try FileManager.default.removeItem(at: setup.installFolder.appending(path: "winhttp.dll"))
        #expect(try setup.status().mod == .needsRepair(["winhttp.dll"]))
        #expect(throws: LaunchError.self) { try setup.prepare(.vr) }
        try await setup.install(downloader: ModDownloader([:]))
        #expect(try setup.status().mod == .installed)

        let newer = ["Mod.dll": "mod 2", "version.dll": "proxy 2"]
        let update = try fixture.setup(fixture.recipe(version: "2.0", files: newer))
        #expect(try update.status().mod == .updateAvailable(from: "1.0"))
        try await update.install(downloader: ModDownloader(newer))
        #expect(fixture.gameFiles == ["Game.exe", "Mod.dll", "openxr_loader.dll", "version.dll"], "files the new version dropped are gone")
        #expect(fixture.read("\(fixture.game)/Mod.dll") == "mod 2")
    }

    @Test func aFailedInstallChangesNothing() async throws {
        let fixture = try GameFixture()
        let setup = try fixture.setup()
        await #expect(throws: (any Error).self) { try await setup.install(downloader: ModDownloader(["winhttp.dll": "tampered", "Mod.dll": "mod 1"])) }
        #expect(fixture.gameFiles == ["Game.exe"] && fixture.defaults == nil)
        // NotProton's entries belong to something else, which is only found after the files are in place.
        try fixture.home.write("\(GameFixture.support)/plugins/threshold-xr-games.conf", "# mine\n[X]\n")
        await #expect(throws: (any Error).self) { try await setup.install(downloader: ModDownloader(fixture.mod)) }
        #expect(fixture.gameFiles == ["Game.exe"])
        #expect(try setup.status().mod == .notInstalled)
    }

    @Test func aGameUpdateLeavesTheModAsleep() async throws {
        let fixture = try GameFixture()
        let setup = try fixture.setup()
        try await setup.install(downloader: ModDownloader(fixture.mod))
        try setup.choose(steamPlay: .vr)
        let manifest = "\(GameFixture.steam)/steamapps/appmanifest_42.acf"
        try fixture.home.write(manifest, try #require(fixture.read(manifest)).replacingOccurrences(of: "\"100\"", with: "\"101\""))
        #expect(throws: LaunchError.self) { try setup.prepare(.vr) }
        try setup.settle()
        #expect(fixture.defaults == "windows NOTPROTON_TXR_FLAT_42\n")
        #expect(fixture.row(.vr) == nil && fixture.row(.flat)?.values("overrides") == [])
        #expect(fixture.row(.flat)?.values("env") == ["CX_GRAPHICS_BACKEND=dxmt"])
        await #expect(throws: (any Error).self) { try await setup.install(downloader: ModDownloader(fixture.mod)) }
    }

    @Test func needsANotProtonThatPicksFilesForOneGame() throws {
        let released = "np_feat_defaults_read\n[ x ] || np_feat_pick_variants\napp_id=\"$STEAM_COMPAT_APP_ID\"\n"
        // Each fixture's files go with it, so keep them while they are read.
        let old = try GameFixture(runScript: released), current = try GameFixture(), bare = try GameFixture(plugin: false)
        #expect(try old.setup().status().notProtonProblem?.contains("Update NotProton") == true)
        #expect(try current.setup().status().notProtonProblem == nil)
        #expect(try bare.setup().status().isPluginInstalled == false)
    }

    @Test func followsANewPlugin() async throws {
        let fixture = try GameFixture()
        let setup = try fixture.setup()
        try await setup.install(downloader: ModDownloader(fixture.mod))
        try fixture.writePlugin("two")
        #expect(GameSetup.settleAll(context: fixture.home.context(), recipes: [42: setup.recipe]) == [])
        #expect(fixture.row(.vr)?.values("stage").first?.contains("composition-two") == true)
        #expect(try setup.status().mod == .installed)
    }

    @Test func tellsTheGameFromItsRunner() {
        func entry(_ arguments: String...) -> ProcessTable.Entry { .init(pid: 2, parent: 1, arguments: arguments) }
        #expect(!GameSetup.gameHasStarted("Game.exe", table: [entry("/bin/sh", "run", "/Steam/common/Game/Game.exe")]))
        #expect(GameSetup.gameHasStarted("Game.exe", table: [entry("S:\\common\\Game\\game.exe")]))
        #expect(!GameSetup.gameHasStarted("Game.exe", table: [entry("S:\\common\\Other\\OtherGame.exe")]))
    }

    @Test func applicationsOffersTheGameAndFlatNeedsNoHeadset() async throws {
        let fixture = try GameFixture()
        let setup = try fixture.setup()
        let game = SteamGame(appID: 42, name: "Game", installFolder: setup.installFolder, hasVRLaunch: false, setup: setup)
        #expect(LaunchTarget(steamGame: game).unavailableReasons.count == 1)
        try await setup.install(downloader: ModDownloader(fixture.mod))
        var target = LaunchTarget(steamGame: game)
        #expect(target.unavailableReasons.isEmpty && target.playMode == .vr)
        target.playMode = .flat
        #expect(target.id == "steam.42")
    }

    /// Sets up the bundled recipes in a copy of a real home folder: `THRESHOLD_GAME_SETUP_HOME` names the
    /// copy, which is changed, and `THRESHOLD_GAME_SETUP_FILES` a folder with the mod's files.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["THRESHOLD_GAME_SETUP_HOME"] != nil))
    func setsUpACopyOfARealGame() async throws {
        let environment = ProcessInfo.processInfo.environment
        let home = URL(fileURLWithPath: try #require(environment["THRESHOLD_GAME_SETUP_HOME"]))
        try #require(home.standardizedFileURL != FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL)
        let context = DiscoveryContext(homeDirectory: home, userID: 501, environment: [:])
        let setups = GameSetup.installed(context: context)
        try #require(!setups.isEmpty)
        for setup in setups {
            print("before:", try setup.status().mod)
            try await setup.install(localFiles: environment["THRESHOLD_GAME_SETUP_FILES"].map { URL(fileURLWithPath: $0) })
            let status = try setup.status()
            print("after:", status)
            #expect(status.mod == .installed && status.vrProblem == nil)
            if setup.recipe.macCopy != nil {
                guard let runtime = environment["THRESHOLD_GAME_SETUP_RUNTIME"] else { continue }
                // Runs the VR copy for 40 seconds. Steam has to be open.
                let game = SteamGame(appID: setup.recipe.steamAppID, name: setup.recipe.name, installFolder: setup.installFolder,
                                     hasVRLaunch: false, setup: setup)
                let process = try await setup.start(LaunchTarget(steamGame: game), mode: .vr,
                                                    environment: environment.merging(["XR_RUNTIME_JSON": runtime]) { _, new in new },
                                                    logDirectory: home.appending(path: "Library/Logs"))
                try await Task.sleep(for: .seconds(40))
                #expect(setup.isRunning)
                process.requestStop()
                print("ended:", await process.waitForExit())
                #expect(!setup.isRunning)
                continue
            }
            try setup.prepare(.vr)
            #expect(setup.rows.currentDefault(appID: setup.recipe.steamAppID) == .vr)
        }
    }
}

/// A Mac game in a temporary Steam library, with a mod that patches one file and adds another.
private struct MacGameFixture {
    let home = try! TemporaryDirectory()
    static let common = "Library/Application Support/Steam/steamapps/common"
    static let program = "Contents/Resources/program.dll"
    static let original = "original program code\n", changed = "changed program code for VR\n"
    /// `make-patch.py` in ObraDinnVR, from `original` to `changed`.
    static let patch = Data(base64Encoded: "QlNESUZGNDArAAAAAAAAAA4AAAAAAAAAHAAAAAAAAABCWmg5MUFZJlNZMQhThAAAAGAARAgABCAAMM00EhpnAPF3JFOFCQMQhThAQlpoORdyRThQkAAAAABCWmg5MUFZJlNZkxDwjwAABNOAABBAABEAL8PQACAAIoMammNIUwAE03cu4Cz3jEUhSqxrxZRfxdyRThQkJMQ8I8A=")!
    let copy = "\(Self.common)/Game VR (Threshold XR)"
    let data = "Library/Application Support/Threshold XR/Game Mods/game"

    init() throws {
        try home.write("\(Self.common)/Game/Game.app/Contents/MacOS/Game", """
            #!/bin/sh
            { pwd; echo "$XR_RUNTIME_JSON"; echo "$MOD_DATA"; echo "$SteamAppId"; echo "$*"; } > "$MOD_DATA/started"
            while :; do sleep 0.2; done
            """, executable: true)
        try home.write("\(Self.common)/Game/Game.app/\(Self.program)", Self.original)
        try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": "com.example.game", "CFBundleName": "Game", "Other": 1],
                                           format: .xml, options: 0)
            .write(to: home.url.appending(path: "\(Self.common)/Game/Game.app/Contents/Info.plist"))
        try home.write("Library/Application Support/Steam/steamapps/appmanifest_42.acf",
                       "\"AppState\" { \"appid\" \"42\" \"name\" \"Game\" \"StateFlags\" \"4\" \"installdir\" \"Game\" \"buildid\" \"100\" }")
        try home.write("Library/Application Support/com.example.game/Save-1.txt", "desktop progress")
        try home.write("Library/Application Support/com.example.game/other.log", "log")
        try home.write("mod/Mod.dll", "mod")
        try Self.patch.write(to: home.url.appending(path: "mod/program.dll.bsdiff"))
        for architecture in ["arm64", "x86_64"] { try home.write("runtime/macos-\(architecture)/monado.json", "{}") }
    }

    func recipe(version: String = "1.0", result: String = Self.changed, change: ([String: Any]) -> [String: Any] = { $0 }) throws -> GameRecipe {
        func digest(_ text: String) -> String { ReleaseRepository.digest(Data(text.utf8)) }
        return try GameRecipe.decode(JSONSerialization.data(withJSONObject: [
            "schema": GameRecipe.schema, "id": "game", "name": "Game", "steam_app_id": 42, "executable": "Game", "builds": ["100"],
            "mod": ["name": "Mod", "version": version, "repository": "NikNakk/Mod", "tag": "v1", "released": false, "logs": [], "settings": [],
                    "files": [["path": "Mod.dll", "size": 3, "sha256": digest("mod")],
                              ["path": "program.dll.bsdiff", "size": Self.patch.count, "sha256": ReleaseRepository.digest(Self.patch)]]],
            "mac_copy": change([
                "app": "Game.app", "name": "GameVR", "bundle_id": "com.example.gamevr", "architecture": "x86_64", "openxr_name": "Game VR",
                "originals": [Self.program: digest(Self.original)],
                "patches": [["path": Self.program, "file": "program.dll.bsdiff", "sha256": digest(result)]],
                "additions": ["Contents/Plugins/Mod.dll": "Mod.dll"], "links": ["Contents/Other/deep/Mod.dll": "Contents/Plugins/Mod.dll"],
                "arguments": ["-windowed"],
                "saves": ["folder": "saves/play", "import_from": "Library/Application Support/com.example.game", "prefix": "Save-"],
            ]),
            "vr": ["env": ["MOD_DATA": "{data}"]], "flat": ["env": [:] as [String: String]],
        ] as [String: Any]))
    }

    func setup(_ recipe: GameRecipe? = nil) throws -> GameSetup {
        GameSetup(recipe: try recipe ?? self.recipe(), installFolder: home.url.appending(path: "\(Self.common)/Game"), home: home.url)
    }
    var modFiles: URL { home.url.appending(path: "mod") }
    func read(_ path: String) -> String? { try? String(contentsOf: home.url.appending(path: path), encoding: .utf8) }
    func exists(_ path: String) -> Bool { FileProbe.exists(home.url.appending(path: path)) }
    /// Hidden folders are work left behind.
    var library: [String] { (try? FileManager.default.contentsOfDirectory(atPath: home.url.appending(path: Self.common).path))?.sorted() ?? [] }
}

struct MacGameSetupTests {
    @Test func makesASeparateCopyAndLeavesTheGameAlone() async throws {
        let fixture = try MacGameFixture()
        let setup = try fixture.setup()
        let game = "\(MacGameFixture.common)/Game/Game.app", copy = "\(fixture.copy)/GameVR.app"
        #expect(try setup.status().mod == .notInstalled)
        try await setup.install(localFiles: fixture.modFiles)
        let status = try setup.status()
        #expect(status.mod == .installed && status.vrProblem == nil)
        #expect(fixture.library == ["Game", "Game VR (Threshold XR)"])
        #expect(fixture.read("\(game)/\(MacGameFixture.program)") == MacGameFixture.original)
        #expect(!fixture.exists("\(game)/Contents/Plugins"))
        #expect(fixture.read("\(copy)/\(MacGameFixture.program)") == MacGameFixture.changed)
        #expect(fixture.read("\(copy)/Contents/Other/deep/Mod.dll") == "mod", "the link leads to the added file")
        let info = FileProbe.readPlist(fixture.home.url.appending(path: "\(copy)/Contents/Info.plist"))
        #expect(info?["CFBundleIdentifier"] as? String == "com.example.gamevr" && info?["Other"] as? Int == 1)
        #expect(fixture.read("\(fixture.data)/saves/play/Save-1.txt") == "desktop progress")
        #expect(!fixture.exists("\(fixture.data)/saves/play/other.log"))
        // Nothing for NotProton, which only runs Windows games.
        try setup.settle()
        #expect(!fixture.exists("Library/Application Support/notproton"))
    }

    @Test func repairsAndRemovesButKeepsVRSaves() async throws {
        let fixture = try MacGameFixture()
        let setup = try fixture.setup()
        try await setup.install(localFiles: fixture.modFiles)
        try fixture.home.write("\(fixture.data)/saves/play/Save-1.txt", "VR progress")
        try fixture.home.write("\(fixture.copy)/GameVR.app/\(MacGameFixture.program)", "damaged")
        #expect(try setup.status().mod == .needsRepair(["program.dll"]))
        try await setup.install()
        #expect(try setup.status().mod == .installed)
        #expect(fixture.library == ["Game", "Game VR (Threshold XR)"])
        try setup.remove()
        #expect(fixture.library == ["Game"])
        #expect(try setup.status().mod == .notInstalled)
        try await setup.install()
        #expect(fixture.read("\(fixture.data)/saves/play/Save-1.txt") == "VR progress", "saves are only copied once")
    }

    @Test func aFailedInstallKeepsTheWorkingCopy() async throws {
        let fixture = try MacGameFixture()
        // A patch whose result isn't the one tested.
        await #expect(throws: (any Error).self) { try await fixture.setup(fixture.recipe(result: "other")).install(localFiles: fixture.modFiles) }
        #expect(fixture.library == ["Game"])
        let setup = try fixture.setup()
        try await setup.install(localFiles: fixture.modFiles)
        await #expect(throws: (any Error).self) {
            try await fixture.setup(fixture.recipe(version: "2.0", result: "other")).install(localFiles: fixture.modFiles)
        }
        #expect(try setup.status().mod == .installed)
        #expect(fixture.library == ["Game", "Game VR (Threshold XR)"])
    }

    @Test func refusesAChangedGameAndSomeoneElsesFolder() async throws {
        let fixture = try MacGameFixture()
        let setup = try fixture.setup()
        try fixture.home.write("\(fixture.copy)/mine.txt", "mine")
        #expect(try setup.status().mod == .blocked(["Game VR (Threshold XR)"]))
        await #expect(throws: (any Error).self) { try await setup.install(localFiles: fixture.modFiles) }
        try setup.remove()
        #expect(fixture.read("\(fixture.copy)/mine.txt") == "mine")

        let changed = try MacGameFixture()
        try changed.home.write("\(MacGameFixture.common)/Game/Game.app/\(MacGameFixture.program)", "already modded")
        await #expect(throws: (any Error).self) { try await changed.setup().install(localFiles: changed.modFiles) }
        #expect(changed.library == ["Game"])
    }

    @Test func startsTheCopyWithTheMatchingRuntime() async throws {
        let fixture = try MacGameFixture()
        let setup = try fixture.setup()
        let game = SteamGame(appID: 42, name: "Game", installFolder: setup.installFolder, hasVRLaunch: false, setup: setup)
        try await setup.install(localFiles: fixture.modFiles)
        let target = LaunchTarget(steamGame: game)
        #expect(target.unavailableReasons.isEmpty && target.clientNameCandidates.contains("game vr"))
        let logs = fixture.home.url.appending(path: "logs")
        await #expect(throws: LaunchError.self) { try await setup.start(target, mode: .vr, environment: [:], logDirectory: logs) }

        let runtime = fixture.home.url.appending(path: "runtime").path
        let environment = ["PATH": "/usr/bin:/bin", "XR_RUNTIME_JSON": "\(runtime)/macos-arm64/monado.json"]
        let process = try await setup.start(target, mode: .vr, environment: environment, logDirectory: logs)
        for _ in 0..<100 where fixture.read("\(fixture.data)/started")?.hasSuffix("-windowed\n") != true { try await Task.sleep(for: .milliseconds(50)) }
        let started = try #require(fixture.read("\(fixture.data)/started")).split(separator: "\n").map(String.init)
        #expect(started[0].hasSuffix("Game VR (Threshold XR)"))
        #expect(started[1] == "\(runtime)/macos-x86_64/monado.json")
        #expect(started[2].hasSuffix(fixture.data) && started[3] == "42" && started[4] == "-windowed")
        #expect(setup.isRunning)
        await #expect(throws: (any Error).self) { try await setup.install() }
        process.forceStop()
        _ = await process.waitForExit()
        #expect(!setup.isRunning)
    }

    @Test func recipesStayInsideTheApp() throws {
        let fixture = try MacGameFixture()
        for change in [["app": "../Game.app"], ["additions": ["../../x": "Mod.dll"]], ["links": ["Contents/x": "/etc/hosts"]],
                       ["additions": ["Contents/x": "missing.dll"]], ["architecture": "ppc"]] as [[String: Any]] {
            #expect(throws: (any Error).self, "\(change)") { try fixture.recipe { $0.merging(change) { _, new in new } } }
        }
    }

    @Test func unreleasedModsAreListedOnlyForDevelopersOrOnceInstalled() async throws {
        let fixture = try MacGameFixture()
        let recipes: [UInt32: GameRecipe] = [42: try fixture.recipe()]
        let setup = try #require(GameSetup.installed(context: fixture.home.context(), recipes: recipes).first)
        #expect(!setup.isOffered(showsUnreleased: false) && setup.isOffered(showsUnreleased: true))
        try await setup.install(localFiles: fixture.modFiles)
        #expect(setup.isOffered(showsUnreleased: false))
    }
}
