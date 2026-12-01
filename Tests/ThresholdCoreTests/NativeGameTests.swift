import CryptoKit
import Foundation
import Testing
@testable import ThresholdCore

struct NativeGameTests {
    static let uuid = "C72D3F73-25F4-333B-9108-83432E09E687"

    /// A thin 64-bit Mach-O header with an unrelated command and LC_UUID.
    static func machO(_ uuid: String) -> Data {
        func le(_ value: UInt32) -> [UInt8] { withUnsafeBytes(of: value.littleEndian, Array.init) }
        let bytes = withUnsafeBytes(of: UUID(uuidString: uuid)!.uuid, Array.init)
        var data = [UInt8]()
        for word in [0xfeed_facf, 0x0100_000c, 0, 2, 2, 40, 0, 0] as [UInt32] { data += le(word) }
        data += le(0x32) + le(16) + [UInt8](repeating: 0, count: 8)
        data += le(0x1b) + le(24) + bytes
        return Data(data)
    }

    static let definition = """
    {"schema": "threshold-xr/native-game-definition-1", "name": "Test Game", "bundle_id": "com.example.game",
     "executable": "Game-Mac", "engine": "unreal-4.27",
     "launch": {"steam_app_id": 42, "app": "Game.app", "arguments": ["-emulatestereo"],
                "settings_file": "Library/Preferences/Game.ini", "log_prefix": "game"},
     "builds": [{"uuid": "\(uuid)", "note": "Steam build 1", "addresses": {"_GEngine": "0x1"}}]}
    """
    static let settings = """
    {"schema": "threshold-xr/native-game-settings-1", "game": "Test Game", "bundle_id": "com.example.game", "executable": "Game-Mac",
     "profile_schema": "threshold-xr/native-game-1", "settings": [
      {"name": "enabled", "label": "Move", "section": "View", "patch": "head-movement", "kind": "toggle", "default": true},
      {"name": "cap", "label": "Cap", "section": "Picture", "patch": "frame-rate", "kind": "number", "default": 90, "unit": " fps",
       "min": -1, "max": 500, "choices": [{"value": 0, "label": "No cap"}, {"value": 90, "label": "90 fps"}]},
      {"name": "mode", "label": "Sun", "section": "Picture", "patch": "sun-shadows", "kind": "choice", "default": "shared",
       "choices": [{"value": "shared", "label": "Shared"}, {"value": "separate", "label": "Separate"}]},
      {"name": "r.ScreenPercentage", "label": "Resolution", "section": "Test Game", "kind": "console", "default": null, "unit": "%",
       "min": 10, "max": 200, "choices": [{"value": 50, "label": "50%"}, {"value": 100, "label": "100%"}]}]}
    """

    @discardableResult
    static func writePackage(_ home: TemporaryDirectory, at path: String = "Library/Application Support/Threshold XR/Native XR",
                             version: String = "abc") throws -> URL {
        let files = ["lib/NativeXRProbe.dylib": "library", "games/game.json": definition, "games/game.view-offset.txt": "x",
                     "settings/game.json": settings]
        for (name, text) in files { try home.write("\(path)/\(name)", text) }
        let sums = files.mapValues { SHA256.hash(data: Data($0.utf8)).map { String(format: "%02x", $0) }.joined() }
        let manifest: [String: Any] = ["schema": "threshold-xr/native-xr-package-1", "version": version, "commit": "c",
                                       "library": "lib/NativeXRProbe.dylib", "games": ["game"], "files": sums]
        let data = try JSONSerialization.data(withJSONObject: manifest)
        try home.write("\(path)/native-xr.json", String(decoding: data, as: UTF8.self))
        return home.url.appending(path: path)
    }

    /// Steam with the game in a second library.
    static func installGame(_ home: TemporaryDirectory, uuid: String = uuid, bundle: String = "com.example.game") throws {
        let steam = "Library/Application Support/Steam"
        try home.write("\(steam)/steamapps/libraryfolders.vdf",
                       "\"libraryfolders\"\n{\n\t\"0\" { \"path\" \"\(home.url.appending(path: "SSD").path)\" }\n}\n")
        try home.write("SSD/steamapps/appmanifest_42.acf",
                       "\"AppState\"\n{\n\t\"appid\" \"42\"\n\t\"name\" \"Test Game\"\n\t\"StateFlags\" \"4\"\n\t\"installdir\" \"The Game\"\n}\n")
        let app = "SSD/steamapps/common/The Game/Game.app/Contents"
        let info = try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": bundle, "CFBundleExecutable": "Game-Mac"], format: .xml, options: 0)
        try home.write("\(app)/Info.plist", String(decoding: info, as: UTF8.self))
        let executable = try home.write("\(app)/MacOS/Game-Mac", "", executable: true)
        try machO(uuid).write(to: executable)
    }

    /// A selected stack with a loader and a runtime.
    static func selectStack(_ home: TemporaryDirectory, nativeXR: URL? = nil) throws {
        let loader = try home.write("stack/libopenxr_loader.dylib", "")
        let runtime = try home.write("stack/openxr_monado.json", "{}")
        var components = ["openxr_loader": loader.path]
        if let nativeXR { components["native_xr"] = nativeXR.path }
        let stack: [String: Any] = ["schema": "threshold-xr/launch-stack-1", "native": ["components": components, "runtime_json": runtime.path]]
        try home.write("Library/Application Support/Threshold XR/selected-launch-stack.json",
                       String(decoding: JSONSerialization.data(withJSONObject: stack), as: UTF8.self))
    }

    private func setting(_ id: String, _ settings: NativeGameSettings) throws -> NativeGameSettings.Setting {
        try #require(settings.settings.first { $0.id == id })
    }

    @Test func listsAnInstalledGameWithOnlyWhatItNeeds() throws {
        let home = try TemporaryDirectory()
        try Self.writePackage(home)
        try Self.installGame(home)
        try Self.selectStack(home)
        let context = home.context(environment: ["HOME": "/elsewhere", "SECRET": "x"])
        let catalog = ApplicationCatalog.load(context: context)
        let target = try #require(catalog.targets(from: .native).first)
        #expect(target.id == "native.game" && target.title == "Test Game" && target.kind == .nativeGame)
        #expect(target.url.path.hasSuffix("SSD/steamapps/common/The Game/Game.app"))
        #expect(target.unavailableReasons.isEmpty)
        #expect(target.arguments == ["-windowed", "-ResX=1600", "-ResY=900", "-emulatestereo", "-norhithread"])
        #expect(target.openXRApplicationName == "Test Game" && target.processName == "Game-Mac")
        let environment = target.environment
        #expect(environment["DYLD_INSERT_LIBRARIES"]?.hasSuffix("Native XR/lib/NativeXRProbe.dylib") == true)
        #expect(environment["THRESHOLD_NATIVE_GAME_FILE"]?.hasSuffix("games/game.json") == true)
        #expect(environment["THRESHOLD_NATIVE_PROFILE_FILE"]?.hasSuffix("Threshold XR/Native Games/com.example.game.json") == true)
        #expect(environment["UE_OPENXR_LOADER_LIBRARY"]?.hasSuffix("stack/libopenxr_loader.dylib") == true)
        #expect(environment["XR_RUNTIME_JSON"]?.hasSuffix("stack/openxr_monado.json") == true)
        #expect(environment["SteamAppId"] == "42" && environment["THRESHOLD_NATIVE_XR_FRAMES"] == "0")
        #expect(environment["SECRET"] == nil && environment["HOME"] == nil)
        // Its own resolution, then the player's.
        try home.write("Library/Preferences/Game.ini", "[x]\r\nResolutionSizeX=2561\r\nResolutionSizeY=1440\r\n")
        #expect(ApplicationCatalog.load(context: context).targets(from: .native).first?.environment["THRESHOLD_NATIVE_RESOLUTION"] == "2560x1440")
        try home.write("Library/Application Support/Threshold XR/Native Games/com.example.game.json",
                       #"{"schema": "threshold-xr/native-game-1", "launch": {"resolution": "1920x1080"}}"#)
        let chosen = ApplicationCatalog.load(context: context).targets(from: .native).first
        #expect(chosen?.environment["THRESHOLD_NATIVE_RESOLUTION"] == "1920x1080" && chosen?.arguments.contains("-ResX=1920") == true)
    }

    @Test func withoutAPackageOrTheGameThereIsNothing() throws {
        let home = try TemporaryDirectory()
        try Self.installGame(home)
        var catalog = ApplicationCatalog.load(context: home.context())
        #expect(catalog.targets(from: .native).isEmpty && catalog.problem(.native) == nil)
        #expect(ComponentDiscovery(context: home.context()).nativeXR().state == .notFound)
        let other = try TemporaryDirectory()
        try Self.writePackage(other)
        catalog = ApplicationCatalog.load(context: other.context())
        #expect(catalog.targets(from: .native).isEmpty && catalog.problem(.native) == nil)
        #expect(ComponentDiscovery(context: other.context()).nativeXR().state == .detected)
    }

    @Test func findsAGameWhoseSteamRecordIsDamaged() async throws {
        let home = try TemporaryDirectory()
        try Self.writePackage(home)
        try Self.installGame(home)
        try Self.selectStack(home)
        try home.write("SSD/steamapps/appmanifest_42.acf", "")
        let target = try #require(ApplicationCatalog.load(context: home.context()).targets(from: .native).first)
        #expect(target.url.path.hasSuffix("SSD/steamapps/common/The Game/Game.app") && target.unavailableReasons.isEmpty)
        #expect(LaunchPreflight.check(target, monado: nil, alreadyRunning: false).contains { $0.severity == .info && $0.message.contains("does not list") })
        try Self.installGame(home, bundle: "com.example.other")
        try home.write("SSD/steamapps/appmanifest_42.acf", "")
        #expect(ApplicationCatalog.load(context: home.context()).targets(from: .native).isEmpty)
    }

    @Test func saysWhyAGameCannotStart() throws {
        let home = try TemporaryDirectory()
        let package = try Self.writePackage(home)
        try Self.installGame(home, uuid: "00000000-0000-0000-0000-000000000001")
        try Self.selectStack(home)
        func reasons() -> [String] { ApplicationCatalog.load(context: home.context()).targets(from: .native).first?.unavailableReasons ?? ["no target"] }
        #expect(reasons() == ["this version of the game is not supported yet (build 00000000-0000-0000-0000-000000000001)"])
        try Self.installGame(home, bundle: "com.example.other")
        #expect(reasons().count == 1 && reasons()[0].contains("not the one expected"))
        try Self.installGame(home)
        #expect(reasons().isEmpty)
        // A changed library, then a missing loader.
        try home.write("Library/Application Support/Threshold XR/Native XR/lib/NativeXRProbe.dylib", "changed")
        #expect(reasons().count == 1 && reasons()[0].contains("lib/NativeXRProbe.dylib"))
        try Self.writePackage(home)
        try FileManager.default.removeItem(at: home.url.appending(path: "stack/libopenxr_loader.dylib"))
        #expect(reasons() == ["no OpenXR loader was found"])
        // A package that cannot be read is reported, not skipped for another.
        try home.write("Library/Application Support/Threshold XR/Native XR/native-xr.json", "{}")
        let catalog = ApplicationCatalog.load(context: home.context())
        #expect(catalog.targets(from: .native).isEmpty && catalog.problem(.native)?.contains(package.path) == true)
        #expect(ComponentDiscovery(context: home.context()).nativeXR().state == .partial)
    }

    @Test func packageComesFromTheOverrideThenTheStackThenTheInstalledOne() throws {
        let home = try TemporaryDirectory()
        try Self.writePackage(home, version: "installed")
        let stack = try Self.writePackage(home, at: "packages/native-xr", version: "stack")
        let mine = try Self.writePackage(home, at: "mine", version: "mine")
        #expect(try NativeXRPackage.locate(context: home.context())?.manifest.version == "installed")
        try Self.selectStack(home, nativeXR: stack.appending(path: "native-xr.json"))
        #expect(try NativeXRPackage.locate(context: home.context())?.manifest.version == "stack")
        #expect(try NativeXRPackage.locate(context: home.context(overrides: ["native-xr": mine.path]))?.manifest.version == "mine")
        #expect(try NativeXRPackage.locate(context: home.context(overrides: ["native-xr": home.url.appending(path: "none").path])) == nil)
    }

    @Test func refusesPathsOutsideThePackage() throws {
        let home = try TemporaryDirectory()
        let sum = String(repeating: "0", count: 64)
        try home.write("bad/native-xr.json", """
        {"schema": "threshold-xr/native-xr-package-1", "version": "1", "library": "../evil.dylib", "games": [], "files": {"../evil.dylib": "\(sum)"}}
        """)
        #expect(throws: NativeXRPackage.Problem.self) { try NativeXRPackage.read(home.url.appending(path: "bad"), source: .userOverride) }
        for (from, to) in [("\"Game.app\"", "\"../Game.app\""), ("\"Game-Mac\"", "\"../Game-Mac\""), ("definition-1", "definition-9")] {
            let text = Self.definition.replacingOccurrences(of: from, with: to)
            #expect(throws: (any Error).self) { try JSONDecoder().decode(NativeGameDefinition.self, from: Data(text.utf8)) }
        }
    }

    @Test func readsABuildUUID() throws {
        let home = try TemporaryDirectory()
        let file = home.url.appending(path: "a")
        try Self.machO(Self.uuid).write(to: file)
        #expect(MachOImage.uuid(file) == Self.uuid)
        try Self.machO(Self.uuid).prefix(50).write(to: file)
        #expect(MachOImage.uuid(file) == nil)
        try Data("not a program, whatever its length may turn out to be".utf8).write(to: file)
        #expect(MachOImage.uuid(file) == nil)
    }

    @Test func resolutionsTheProbeWouldRefuseAreNotOffered() {
        #expect(NativeGameResolution("1920x1080")?.text == "1920x1080")
        for bad in ["", "1921x1080", "100x100", "1920", "1920x1080x2", "axb", "99999x1000"] { #expect(NativeGameResolution(bad) == nil) }
    }

    @Test func settingsKeepWhatTheyDoNotKnowAndStoreOnlyChanges() throws {
        let home = try TemporaryDirectory()
        let package = try NativeXRPackage.read(Self.writePackage(home), source: .knownLocation)
        let settings = try NativeGameSettings.read(package.settings(of: "game"))
        #expect(settings.sections.map(\.title) == ["View", "Picture", "Test Game"])
        let url = try home.write("profile.json", """
        {"schema": "threshold-xr/native-game-1", "extra": {"a": 1}, "console": {"r.Other": 2, "r.ScreenPercentage": 100},
         "patches": {"frame-rate": {"cap": 9000, "later": true}, "unknown": {"x": 1}, "head-movement": {"enabled": false}}}
        """)
        var profile = try NativeGameProfile.read(url)
        let cap = try setting("frame-rate.cap", settings), move = try setting("head-movement.enabled", settings)
        let mode = try setting("sun-shadows.mode", settings), percent = try setting("r.ScreenPercentage", settings)
        #expect(profile.value(cap) == .number(90))          // 9000 is not accepted
        #expect(profile.value(move) == .bool(false) && profile.value(mode) == .text("shared") && profile.value(percent) == .number(100))
        #expect(cap.label(for: .number(0)) == "No cap" && cap.label(for: .number(72)) == "72 fps" && percent.label(for: nil) == "Game's own")
        profile.set(.text("nonsense"), for: mode)
        #expect(profile.value(mode) == .text("shared"))
        profile.set(.text("separate"), for: mode)
        profile.set(.number(72.6), for: cap)
        profile.set(.bool(true), for: move)                 // the default, so not stored
        profile.set(nil, for: percent)
        profile.resolution = NativeGameResolution("2560x1440")
        try profile.write(to: url, settings: settings)
        let json = try #require(FileProbe.readJSONObject(url))
        let patches = try #require(json["patches"] as? [String: [String: Any]])
        #expect(patches["head-movement"] == nil && patches["unknown"]?["x"] as? Int == 1 && patches["frame-rate"]?["later"] as? Bool == true)
        #expect(patches["sun-shadows"]?["mode"] as? String == "separate")
        #expect((json["console"] as? [String: Any])?["r.Other"] as? Int == 2 && (json["console"] as? [String: Any])?["r.ScreenPercentage"] == nil)
        #expect((json["extra"] as? [String: Int])?["a"] == 1 && json["schema"] as? String == "threshold-xr/native-game-1")
        #expect(try String(contentsOf: url, encoding: .utf8).contains("\"cap\" : 72.6"))
        #expect(try NativeGameProfile.read(url).resolution?.text == "2560x1440")
        // Saved elsewhere meanwhile, as the headset menu does.
        try home.write("profile.json", #"{"schema": "threshold-xr/native-game-1"}"#)
        #expect(throws: NativeGameProfile.Problem.changed) { try profile.write(to: url, settings: settings) }
        try home.write("profile.json", "not json")
        #expect(throws: NativeGameProfile.Problem.self) { _ = try NativeGameProfile.read(url) }
        var fresh = NativeGameProfile()
        #expect(throws: NativeGameProfile.Problem.changed) { try fresh.write(to: url, settings: settings) }
    }

    /// Starts a real game through `DirectLauncher`. Only when asked:
    /// THRESHOLD_NATIVE_LIVE=GAME, with a JSON file of extra environment for a
    /// simulator in THRESHOLD_NATIVE_LIVE_ENV.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["THRESHOLD_NATIVE_LIVE"] != nil))
    func startsARealGame() async throws {
        let process = ProcessInfo.processInfo.environment
        let context = DiscoveryContext.current()
        let catalog = ApplicationCatalog.load(context: context)
        var target = try #require(catalog.targets(from: .native).first { $0.id == "native.\(process["THRESHOLD_NATIVE_LIVE"]!)" })
        try #require(target.unavailableReasons == [])
        let extra = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: URL(fileURLWithPath: try #require(process["THRESHOLD_NATIVE_LIVE_ENV"]))))
        target.environment.merge(extra) { $1 }
        let logs = FileManager.default.temporaryDirectory.appending(path: "native-live-\(UUID().uuidString)")
        let launched = try await DirectLauncher().launch(target, logDirectory: logs)
        let log = try #require(launched.logURL)
        print("log \(log.path) pid \(launched.pid)")
        var text = ""
        for _ in 0..<150 {
            try await Task.sleep(for: .seconds(1))
            text = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
            if text.contains("XR_FRAME frame=60") || kill(launched.pid, 0) != 0 { break }
        }
        launched.requestStop()
        let stopper = Task { try await Task.sleep(for: .seconds(20)); launched.forceStop() }
        _ = await launched.waitForExit()
        stopper.cancel()
        #expect(text.contains("THRESHOLD_NATIVE_XR_FRAME frame=60 eyes=2"))
        #expect(!text.contains("THRESHOLD_NATIVE_PRESENT_SKIPPED"))
    }
}
