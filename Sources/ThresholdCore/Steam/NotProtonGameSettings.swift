import Foundation

public struct NotProtonGameSettings: Sendable {
    public enum Graphics: String, CaseIterable, Identifiable, Sendable {
        case dxmt, vulkan, zink
        public var id: Self { self }
        public var title: String {
            switch self {
            case .dxmt: "Direct3D 11 (DXMT)"
            case .vulkan: "Vulkan"
            case .zink: "OpenGL (Zink)"
            }
        }
    }

    public enum Foveation: String, CaseIterable, Identifiable, Sendable {
        case off, balanced, performance, maximum
        public var id: Self { self }
        public var title: String {
            switch self {
            case .off: "Off"
            case .balanced: "Balanced"
            case .performance: "Performance"
            case .maximum: "Maximum"
            }
        }
        var profile: String? {
            switch self {
            case .off, .balanced: nil
            case .performance: "0.25,10,22"
            case .maximum: "0.25,7,18"
            }
        }
    }

    public enum ASW: String, CaseIterable, Identifiable, Sendable {
        case `default`, off, depth, auto, force
        public var id: Self { self }
        public var title: String {
            switch self {
            case .default: "Runtime default"
            case .off: "Off (ATW only)"
            case .depth: "Depth only (ASW 2.0)"
            case .auto: "Auto (ASW 1.0 + 2.0)"
            case .force: "Force half-rate"
            }
        }
        public var envValue: String? {
            self == .default ? nil : rawValue
        }
    }

    public struct Preset: Sendable, Equatable {
        public var graphics: Graphics
        public var openVR: Bool
        public var foveation: Foveation
        public var fixedCentre: Bool
        public var asw: ASW
        public var autoDepth: Bool

        public init(graphics: Graphics = .dxmt, openVR: Bool = false, foveation: Foveation = .off,
                    fixedCentre: Bool = false, asw: ASW = .default, autoDepth: Bool = false) {
            self.graphics = graphics
            self.openVR = openVR
            self.foveation = foveation
            self.fixedCentre = fixedCentre
            self.asw = asw
            self.autoDepth = autoDepth
        }
    }

    public struct Capabilities: Sendable {
        public let gameSettings: Bool
        public let recording: Bool
        public let pluginVariants: Bool
        public let windowsOpenVR: Bool
        public let companions: Bool
        public let openXR: Bool
        public let vulkan: Bool
        public let zink: Bool
        public let foveation: Bool
    }

    private static let marker = "# notproton-game-settings-1"
    private static let plugin = "NOTPROTON_THRESHOLD_XR"
    private let context: DiscoveryContext
    private let support: URL

    public init(context: DiscoveryContext) {
        self.context = context
        support = context.home("Library/Application Support/notproton")
    }

    public var capabilities: Capabilities {
        let installer = NotProtonPluginInstaller(context: context)
        let tools = SteamLibrary.root(context: context).appending(path: "compatibilitytools.d")
        let scripts = installer.runners.compactMap {
            try? String(contentsOf: tools.appending(path: "\($0.id)/run"), encoding: .utf8)
        }
        let features = support.appending(path: "bridge/steam.exe")
        let openVR = "Windows OpenVR runtime from VR_OVERRIDE: %s\n"
        let companions = "NOTPROTON_COMPANIONS"
        let bridgeData = (try? Data(contentsOf: features, options: .mappedIfSafe)) ?? Data()
        let descriptor = (try? String(contentsOf: support.appending(path: "plugins/threshold-xr.conf"), encoding: .utf8)) ?? ""
        func plugin(_ suffix: String = "") -> Bool { descriptor.contains("[\(Self.plugin)\(suffix)]") }
        return Capabilities(
            gameSettings: scripts.contains { $0.contains(Self.marker) },
            recording: scripts.contains { $0.contains("# notproton-recording-1") },
            pluginVariants: scripts.contains { $0.contains("np_feat_pick_variants()") },
            windowsOpenVR: plugin("_OPENVR") && bridgeData.range(of: Data(openVR.utf8)) != nil,
            companions: scripts.contains { $0.contains(companions) } && bridgeData.range(of: Data(companions.utf8)) != nil,
            openXR: plugin(), vulkan: context.runsKosmicKrisp && plugin("_VULKAN"), zink: context.runsKosmicKrisp && plugin("_OPENGL"), foveation: plugin("_FOVEATION")
        )
    }

    public func read(appID: UInt32) throws -> Preset? {
        let file = try settingsURL(appID: appID)
        guard FileProbe.exists(file) else { return nil }
        let lines = try readOwned(file)
        var values: [String: String] = [:]
        for line in lines.dropFirst() {
            let pair = line.split(separator: "=", maxSplits: 1).map(String.init)
            if pair.count == 2 { values[pair[0]] = pair[1] }
        }
        let key = Self.plugin
        guard values[key] == "1" else { return nil }
        let graphics: Graphics = values[key + "_OPENGL"] == "1" ? .zink : values[key + "_VULKAN"] == "1" ? .vulkan : .dxmt
        let profile = values["NOTPROTON_ENV_MWXR_GAZE_FOVEATION_PROFILE"]
        let foveation: Foveation = values[key + "_FOVEATION"] == "1"
            ? Foveation.allCases.first { $0.profile != nil && $0.profile == profile } ?? .balanced : .off
        let asw = values["NOTPROTON_ENV_XRT_ASW"].flatMap(ASW.init(rawValue:)) ?? .default
        let autoDepth = values["NOTPROTON_ENV_TXR_VK_AUTO_DEPTH"] == "1" || values["NOTPROTON_ENV_DXMT_AUTO_DEPTH"] == "1"
        return Preset(graphics: graphics, openVR: values[key + "_OPENVR"] == "1",
                      foveation: foveation, fixedCentre: values["NOTPROTON_ENV_MWXR_GAZE_FOVEATION_FIXED"] == "1",
                      asw: asw, autoDepth: autoDepth)
    }

    public func save(_ preset: Preset?, appID: UInt32) throws {
        let file = try settingsURL(appID: appID)
        if FileProbe.exists(file) { _ = try readOwned(file) }
        let flags = capabilities
        guard flags.gameSettings else {
            throw ReleaseError.invalid("The installed NotProton runner needs per-game settings support.")
        }
        var lines = [Self.marker]
        if let preset {
            guard flags.openXR,
                  !preset.openVR || flags.windowsOpenVR,
                  preset.graphics != .vulkan || flags.vulkan,
                  preset.graphics != .zink || (flags.vulkan && flags.zink),
                  preset.foveation == .off || flags.foveation else {
                throw ReleaseError.invalid("The installed NotProton plugin cannot use this preset.")
            }
            let usesVulkan = preset.graphics != .dxmt
            let usesDXMT = preset.graphics != .vulkan || preset.openVR
            let foveates = preset.foveation != .off
            let key = Self.plugin
            var variants = ["threshold-xr-bridge"]
            if usesDXMT { variants.append("threshold-xr-dxmt") }
            if usesVulkan { variants.append("threshold-xr-vulkan") }
            lines += [
                "CX_GRAPHICS_BACKEND=\(usesDXMT ? "dxmt" : "wined3d")",
                "NOTPROTON_RUNNER_VARIANT=\(variants.joined(separator: "+"))",
                "\(key)=1",
                "\(key)_OPENVR=\(preset.openVR ? 1 : 0)",
                "\(key)_VULKAN=\(usesVulkan ? 1 : 0)",
                "\(key)_OPENGL=\(preset.graphics == .zink ? 1 : 0)",
                "\(key)_FOVEATION=\(foveates ? 1 : 0)",
                "NOTPROTON_ENV_MWXR_GAZE_FOVEATION_FIXED=\(foveates && preset.fixedCentre ? 1 : 0)",
            ]
            if let profile = preset.foveation.profile { lines.append("NOTPROTON_ENV_MWXR_GAZE_FOVEATION_PROFILE=\(profile)") }
            if let asw = preset.asw.envValue { lines.append("NOTPROTON_ENV_XRT_ASW=\(asw)") }
            if preset.autoDepth {
                lines.append(usesVulkan ? "NOTPROTON_ENV_TXR_VK_AUTO_DEPTH=1" : "NOTPROTON_ENV_DXMT_AUTO_DEPTH=1")
            }
        }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: file, options: .atomic)
    }

    public func setRecording(appID: UInt32, id: UUID, pid: Int32) throws {
        guard capabilities.recording, pid > 0 else {
            throw ReleaseError.invalid("The installed NotProton runner cannot start a recording.")
        }
        let file = try recordingURL(appID: appID)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("\(id.uuidString) \(pid)\n".utf8).write(to: file, options: .atomic)
    }

    public func clearRecording(appID: UInt32, id: UUID) throws {
        let file = try recordingURL(appID: appID)
        guard let current = try? String(contentsOf: file, encoding: .utf8),
              current.hasPrefix(id.uuidString + " ") else { return }
        try Data().write(to: file, options: .atomic)
    }

    private func recordingURL(appID: UInt32) throws -> URL {
        try settingsURL(appID: appID, suffix: "recording")
    }

    private func settingsURL(appID: UInt32, suffix: String = "conf") throws -> URL {
        guard appID > 0 else { throw ReleaseError.invalid("Choose a Steam game.") }
        let folder = support.appending(path: "game-settings")
        let file = folder.appending(path: "\(appID).\(suffix)")
        guard FileProbe.symlinkDestination(folder) == nil, FileProbe.symlinkDestination(file) == nil else {
            throw ReleaseError.invalid("The game settings path is a symbolic link.")
        }
        return file
    }

    private func readOwned(_ file: URL) throws -> [Substring] {
        let lines = try String(contentsOf: file, encoding: .utf8).split(whereSeparator: \.isNewline)
        guard lines.first.map(String.init) == Self.marker else { throw ReleaseError.invalid("This settings file is managed outside Threshold XR.") }
        return lines
    }
}
