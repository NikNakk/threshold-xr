import Foundation

/// Versioned Windows inputs live alongside managed NotProton compositions.
public struct NotProtonComponentStore: Sendable {
    public enum Role: String, Codable, CaseIterable, Identifiable, Sendable {
        case monado, bridge, dxmt, xrizer
        /// The Monado client CrossOver Preview's FEX runner loads; its Wine runs as arm64.
        case monadoArm64 = "monado-arm64"
        case vulkanWine = "vulkan-wine"
        case kosmickrisp
        /// The arm64 KosmicKrisp driver and Khronos loader CrossOver Preview's FEX runner uses.
        case kosmickrispArm64 = "kosmickrisp-arm64"
        case zink
        case uevr = "uevr-injector"

        public var id: String { rawValue }
        public var title: String {
            switch self {
            case .monado: "Monado x86_64 Client"
            case .monadoArm64: "Monado arm64 Client (FEX)"
            case .bridge: "Wine XR Bridge"
            case .dxmt: "DXMT"
            case .xrizer: "Windows xrizer"
            case .vulkanWine: "Rebuilt Vulkan Wine (for older bridges and Zink)"
            case .kosmickrisp: "KosmicKrisp x86_64"
            case .kosmickrispArm64: "KosmicKrisp arm64 (FEX)"
            case .zink: "Windows Zink"
            case .uevr: "UEVR Injector"
            }
        }
        public var required: Bool { [.monado, .bridge, .dxmt, .xrizer].contains(self) }
        public var runnerBound: Bool { [.bridge, .dxmt, .vulkanWine].contains(self) }

        public var releaseComponent: String? {
            switch self {
            case .monado, .dxmt, .xrizer: rawValue
            case .monadoArm64: "monado"
            case .bridge, .uevr: "threshold-wine-xr"
            case .zink, .kosmickrisp, .kosmickrispArm64: "kosmickrisp"
            default: nil
            }
        }
    }

    public struct Version: Decodable, Identifiable, Sendable {
        public let role: Role
        public let id: String
        public let label: String
        public let runnerBuild: String?
        public let buildTag: String?
        /// A bridge or DXMT version that carries the arm64 halves FEX runners load.
        public let fex: Bool?
        /// Older importers omitted the i386 files from dual-architecture archives.
        public let win32: Bool?
        /// A bridge version that carries the Vulkan layer for unmodified Wine, for x86_64 and for FEX;
        /// for Zink, a build that exports its textures through that layer.
        public let vulkanLayer: Bool?
        public let vulkanLayerFEX: Bool?
        let origin: Origin?
        /// The installed release manifest it was registered from, if any.
        public var releaseManifestSHA256: String? { origin?.manifestSHA256 }

        struct Origin: Decodable, Sendable {
            let manifestSHA256: String?
            enum CodingKeys: String, CodingKey { case manifestSHA256 = "manifest_sha256" }
        }
        enum CodingKeys: String, CodingKey {
            case role, id, label, fex, win32, origin
            case runnerBuild = "runner_build"
            case buildTag = "build_tag"
            case vulkanLayer = "vulkan_layer"
            case vulkanLayerFEX = "vulkan_layer_fex"
        }
    }

    private struct Composition: Decodable {
        let path: String
    }

    private let context: DiscoveryContext
    private let root: URL

    public init(context: DiscoveryContext) {
        self.context = context
        root = context.home("Library/Application Support/Threshold XR/NotProton/ComponentVersions")
    }

    public var activeMonadoTag: String? {
        let plist = context.home("Library/LaunchAgents/\(MonadoInstallation.serviceLabel).plist")
        guard let executable = (try? LaunchAgentDefinition.load(from: plist))?.program else { return nil }
        return FileProbe.firstEmbeddedString(in: URL(fileURLWithPath: executable), matching: MonadoInstallation.buildTagPattern)
    }

    public func versions() async throws -> [Version] {
        try JSONDecoder().decode([Version].self, from: await run(["list"]))
    }

    public func register(_ role: Role, directory: URL, label: String, runnerBuild: String?,
                         release: InstalledComponentRelease? = nil) async throws -> Version {
        var args = ["register", role.rawValue, directory.path, "--label", label]
        if let runnerBuild { args += ["--runner-build", runnerBuild] }
        if let release { args += ["--release-pin", release.manifestSHA256] }
        return try JSONDecoder().decode(Version.self, from: await run(args))
    }

    /// The installed releases `stack` pins, by the role each fills in a composition.
    public static func releases(of stack: ReleaseStack, installed: [InstalledComponentRelease])
        -> [(role: Role, release: InstalledComponentRelease)] {
        let pins = Set(stack.releases.map(\.manifestSHA256))
        return Role.allCases.compactMap { role in
            guard let component = role.releaseComponent,
                  let release = installed.first(where: { $0.release.component == component && pins.contains($0.manifestSHA256) })
            else { return nil }
            let platforms = Set(release.release.artifacts.map(\.platform))
            switch role {
            case .monado: guard platforms.contains("macos-x86_64") else { return nil }
            case .monadoArm64: guard platforms.contains("macos-arm64") else { return nil }
            case .xrizer, .zink: guard platforms.contains("windows-x86_64") else { return nil }
            case .kosmickrisp: guard platforms.contains("macos-x86_64") else { return nil }
            // Only releases that ship the Khronos loader beside the driver can serve Wine.
            case .kosmickrispArm64:
                let loader = release.directory.appending(path: "macos-arm64/lib/libvulkan.1.dylib")
                guard FileManager.default.fileExists(atPath: loader.path) else { return nil }
            // Bridge releases carry the injector from threshold-wine-xr 520c04e on.
            case .uevr:
                let injector = release.directory.appending(path: "windows-x86_64/uevr/mwxr-uevr-inject.exe")
                guard FileManager.default.fileExists(atPath: injector.path) else { return nil }
            default: break
            }
            return (role, release)
        }
    }

    /// Registers each release for `runnerBuild`, reusing a version already registered from
    /// the same release and build. Returns the version for each role.
    public func register(_ releases: [(role: Role, release: InstalledComponentRelease)],
                         runnerBuild: String) async throws -> [Role: Version] {
        let existing = try await versions()
        var registered: [Role: Version] = [:]
        for (role, release) in releases {
            // A matching release hash alone cannot distinguish a pre-Win32 snapshot.
            let bundledWin32 = (role == .bridge || role == .dxmt) && FileProbe.exists(
                release.directory.appending(path: "windows-x86_64/i386-windows/" +
                    (role == .bridge ? "wineopenxr.dll" : "winemetal.dll")))
            if let version = existing.first(where: {
                (!bundledWin32 || $0.win32 == true) &&
                $0.role == role && $0.releaseManifestSHA256 == release.manifestSHA256 &&
                    (!role.runnerBound || $0.runnerBuild == runnerBuild)
            }) {
                registered[role] = version
            } else {
                registered[role] = try await register(role, directory: release.directory, label: release.release.version,
                                                      runnerBuild: role.runnerBound ? runnerBuild : nil, release: release)
            }
        }
        return registered
    }

    /// `fex` names the NotProton tools of one CrossOver Preview build to serve as well, all with that build.
    public func compose(_ selection: [Role: String], runner: NotProtonPluginInstaller.Runner, monadoTag: String,
                        variants: Bool, uevr: URL?, fex: [NotProtonPluginInstaller.Runner] = []) async throws -> URL {
        var args = ["compose", "--tool", runner.id, "--runner-build", runner.build, "--monado-tag", monadoTag]
        if let build = fex.first?.build {
            guard fex.allSatisfy({ $0.build == build }) else {
                throw ReleaseError.invalid("Choose NotProton tools of one CrossOver Preview build.")
            }
            args += ["--fex-build", build] + fex.flatMap { ["--fex-tool", $0.id] }
        }
        for role in Role.allCases {
            if let id = selection[role] { args += ["--component", "\(role.rawValue)=\(id)"] }
        }
        if variants { args.append("--variants") }
        if let uevr { args += ["--uevr-dir", uevr.path] }
        let result = try JSONDecoder().decode(Composition.self, from: await run(args))
        return URL(fileURLWithPath: result.path)
    }

    /// Result of automatically composing a NotProton plugin from an installed release stack.
    public struct AutoComposition: Sendable {
        public let composition: URL
        public let tools: [String]
        public let vulkan: Bool
        public let opengl: Bool
        public let fex: Bool
        public let uevr: Bool
        public let variants: Bool
    }

    /// Selects the preferred Rosetta base runner and any CrossOver Preview FEX tools to serve alongside it.
    public static func preferredRunners(
        from runners: [NotProtonPluginInstaller.Runner]
    ) -> (base: NotProtonPluginInstaller.Runner, fex: [NotProtonPluginInstaller.Runner])? {
        let rosetta = runners.filter { $0.flavor == .rosetta }
        let previewBuilds = Set(runners.filter { $0.flavor == .fex }.map(\.build))
        guard let base = rosetta.first(where: { !previewBuilds.contains($0.build) }) ?? rosetta.first else {
            return nil
        }
        let fexBuild = previewBuilds.sorted().first
        let fex = fexBuild.map { build in runners.filter { $0.build == build && $0.id != base.id } } ?? []
        return (base, fex)
    }

    /// Picks the best component versions from a stack's registered releases for unmodified CrossOver runners.
    /// Automatically enables Vulkan (KosmicKrisp) and OpenGL (Zink) when the bridge carries the Vulkan interop layer
    /// and `includeVulkan` says this Mac can run KosmicKrisp.
    public static func autoSelection(
        registered: [Role: Version],
        includeFEX: Bool,
        includeUEVR: Bool,
        includeVulkan: Bool = true
    ) -> [Role: String]? {
        guard Role.allCases.filter(\.required).allSatisfy({ registered[$0] != nil }) else { return nil }
        var selection: [Role: String] = [:]
        for role in Role.allCases where role.required {
            selection[role] = registered[role]?.id
        }
        let fexReady = includeFEX && registered[.monadoArm64] != nil
            && registered[.bridge]?.fex == true && registered[.dxmt]?.fex == true
        if fexReady {
            selection[.monadoArm64] = registered[.monadoArm64]?.id
        }
        if includeVulkan, registered[.bridge]?.vulkanLayer == true, let kk = registered[.kosmickrisp] {
            selection[.kosmickrisp] = kk.id
            if fexReady, let kkArm64 = registered[.kosmickrispArm64] {
                selection[.kosmickrispArm64] = kkArm64.id
            }
            if let zink = registered[.zink], zink.vulkanLayer == true {
                selection[.zink] = zink.id
            }
        }
        if includeUEVR, let uevr = registered[.uevr] {
            selection[.uevr] = uevr.id
        }
        return selection
    }

    /// Registers `stack`'s releases for the detected NotProton runner(s) and composes a ready-to-install plugin.
    public func autoCompose(
        stack: ReleaseStack,
        installed: [InstalledComponentRelease],
        uevr: URL? = nil
    ) async throws -> AutoComposition {
        let installer = NotProtonPluginInstaller(context: context)
        guard let picked = Self.preferredRunners(from: installer.runners) else {
            throw ReleaseError.invalid("Finish NotProton's own setup with CrossOver first.")
        }
        let pinned = Self.releases(of: stack, installed: installed)
        let registered = try await register(pinned, runnerBuild: picked.base.build)
        // Without a folder saved by the app, keep the one in use rather than dropping UEVR.
        let validUEVR = (uevr ?? installer.installedUEVRFolder).flatMap { FileProbe.exists($0.appending(path: "UEVRBackend.dll")) ? $0 : nil }
        guard let selection = Self.autoSelection(registered: registered, includeFEX: !picked.fex.isEmpty,
                                                 includeUEVR: validUEVR != nil, includeVulkan: context.runsKosmicKrisp),
              let monadoTag = registered[.monado]?.buildTag else {
            throw ReleaseError.invalid("This stack does not contain all required Windows XR components.")
        }
        let useFEX = selection[.monadoArm64] != nil
        let fexTools = useFEX ? picked.fex : []
        let variants = NotProtonGameSettings(context: context).capabilities.pluginVariants
        let output = try await compose(selection, runner: picked.base, monadoTag: monadoTag,
                                       variants: variants, uevr: selection[.uevr] == nil ? nil : validUEVR,
                                       fex: fexTools)
        return AutoComposition(
            composition: output,
            tools: [picked.base.id] + fexTools.map(\.id),
            vulkan: selection[.kosmickrisp] != nil,
            opengl: selection[.zink] != nil,
            fex: useFEX,
            uevr: selection[.uevr] != nil,
            variants: variants
        )
    }

    private func run(_ args: [String]) async throws -> Data {
        guard let script = Bundle.module.url(forResource: "notproton_components", withExtension: "py",
                                              subdirectory: "PackageManager") else {
            throw ReleaseError.invalid("The Windows XR component manager is missing from this app build.")
        }
        // Without Apple's tools this Python is only a stub that asks to install them.
        guard await DeveloperTools.isInstalled() else {
            throw ReleaseError.invalid("Install Apple's command line tools first. Set Up Threshold XR has a button for it.")
        }
        let result = try await ProcessCommandRunner().run("/usr/bin/python3",
            arguments: ["-B", script.path, "--root", root.path] + args, timeout: 180)
        guard result.succeeded else {
            throw ReleaseError.invalid(result.timedOut ? "The Windows XR component operation timed out." : result.combinedOutput)
        }
        return Data(result.standardOutput.utf8)
    }
}

extension NotProtonComponentStore {
    public func payload(for version: Version) -> URL {
        root.appending(path: "packages/\(version.role.rawValue)/\(version.id)/payload")
    }
}

extension NotProtonComponentStore.Role {
    public var buildPrompt: String {
        switch self {
        case .monado, .monadoArm64: "Choose the Monado prefix, its openxr_monado.json or libopenxr_monado.dylib for this architecture."
        case .xrizer: "Choose vrclient_x64.dll, xrizer’s openvr_api.dll or the folder containing bin/vrclient_x64.dll."
        case .kosmickrisp, .kosmickrispArm64: "Choose the matching ICD JSON, libvulkan_kosmickrisp.dylib or a driver package with its Vulkan loader."
        case .zink: "Choose libgallium_wgl.dll or the folder containing the Windows Zink DLLs."
        case .uevr: "Choose the UEVR injector EXE, guard DLL or a folder containing both."
        case .bridge, .dxmt, .vulkanWine: "Choose the packaged \(title) folder or one replacement binary built for the active CrossOver runner."
        }
    }
}
