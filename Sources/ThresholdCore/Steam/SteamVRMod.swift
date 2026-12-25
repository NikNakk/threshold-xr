import Foundation

/// A VR mod set up for a game that Steam itself does not list as VR.
public enum SteamVRMod: String, Sendable, Hashable, CaseIterable {
    /// UEVR, injected by the Threshold XR NotProton plugin. The choice is NotProton's
    /// per-game setting, which it keeps in the game's Steam launch options.
    case uevr
    /// Black Mesa VR: a `d3d9.dll` stand-in copied into the game's folder.
    case blackMesaVR

    public var title: String {
        switch self {
        case .uevr: "UEVR"
        case .blackMesaVR: "Black Mesa VR"
        }
    }

    /// The mod set up for an installed game, if any. UEVR comes first: it is
    /// switched on and off per launch, while a mod's files stay in place.
    static func detect(appID: UInt32, installFolder: URL, steam: SteamSettings) -> SteamVRMod? {
        if steam.usesNotProton(appID), steam.launchOptionTokens(appID).isSuperset(of: uevrOptions) {
            return .uevr
        }
        if blackMesaVRFiles.allSatisfy({ FileProbe.exists(installFolder.appending(path: $0)) }) {
            return .blackMesaVR
        }
        return nil
    }

    /// The UEVR row depends on the plugin's base row, so both have to be on.
    static let uevrOptions: Set<String> = ["NOTPROTON_THRESHOLD_XR=1", "NOTPROTON_THRESHOLD_XR_UEVR=1"]
    /// The mod's own build stamp, and the proxy DLL the game loads.
    static let blackMesaVRFiles = ["bmvr_build_stamp.txt", "d3d9.dll"]
}

/// The parts of macOS Steam's settings that say how a game is run: the
/// compatibility tool each app is mapped to (`config/config.vdf`) and the
/// current user's launch options (`userdata/<account>/config/localconfig.vdf`).
struct SteamSettings {
    var compatTools: [UInt32: String] = [:]
    var launchOptions: [UInt32: String] = [:]

    static func read(steam: URL) -> SteamSettings {
        var settings = SteamSettings()
        if let config = parse(steam.appending(path: "config/config.vdf")),
           let mapping = config["InstallConfigStore"]?["Software"]?["Valve"]?["Steam"]?["CompatToolMapping"] {
            for (key, entry) in mapping.children {
                if let appID = UInt32(key), let name = entry["name"]?.string, !name.isEmpty {
                    settings.compatTools[appID] = name
                }
            }
        }
        if let account = currentAccount(steam: steam),
           let local = parse(steam.appending(path: "userdata/\(account)/config/localconfig.vdf")),
           let apps = local["UserLocalConfigStore"]?["Software"]?["Valve"]?["Steam"]?["apps"] {
            for (key, entry) in apps.children {
                if let appID = UInt32(key), let options = entry["LaunchOptions"]?.string, !options.isEmpty {
                    settings.launchOptions[appID] = options
                }
            }
        }
        return settings
    }

    func usesNotProton(_ appID: UInt32) -> Bool {
        compatTools[appID]?.lowercased().hasPrefix("notproton") == true
    }

    /// The words before `%command%`: the environment Steam sets for the game.
    func launchOptionTokens(_ appID: UInt32) -> Set<String> {
        guard let options = launchOptions[appID] else { return [] }
        let words = options.split(whereSeparator: \.isWhitespace).map(String.init)
        return Set(words.prefix { $0 != "%command%" })
    }

    /// The variables those words set, by the name the game sees: NotProton passes `NOTPROTON_ENV_X` on as `X`.
    func launchOptionNames(_ appID: UInt32) -> Set<String> {
        Set(launchOptionTokens(appID).compactMap { token in
            guard token.contains("="), let name = token.split(separator: "=", maxSplits: 1).first.map(String.init) else { return nil }
            return name.hasPrefix("NOTPROTON_ENV_") ? String(name.dropFirst("NOTPROTON_ENV_".count)) : name
        })
    }

    /// The `userdata` folder of the user Steam signs in as: the one marked
    /// MostRecent in `config/loginusers.vdf`, else the latest sign-in. Its name
    /// is the account ID, the low 32 bits of the SteamID64.
    static func currentAccount(steam: URL) -> UInt32? {
        guard let users = parse(steam.appending(path: "config/loginusers.vdf"))?["users"]?.children else { return nil }
        let candidates = users.compactMap { key, user -> (account: UInt32, recent: Bool, time: Int)? in
            guard let id = UInt64(key) else { return nil }
            return (UInt32(truncatingIfNeeded: id), user["MostRecent"]?.string == "1",
                    user["Timestamp"]?.string.flatMap(Int.init) ?? 0)
        }
        return candidates.max { ($0.recent ? 1 : 0, $0.time) < ($1.recent ? 1 : 0, $1.time) }?.account
    }

    private static func parse(_ file: URL) -> KeyValue? {
        guard let text = try? String(contentsOf: file, encoding: .utf8) else { return nil }
        return try? KeyValues.parse(text)
    }
}
