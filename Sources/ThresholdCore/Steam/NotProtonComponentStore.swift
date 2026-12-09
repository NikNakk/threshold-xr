import Foundation

/// Versioned Windows inputs live alongside managed NotProton compositions.
public struct NotProtonComponentStore: Sendable {
    public enum Role: String, Codable, CaseIterable, Identifiable, Sendable {
        case monado, bridge, dxmt, xrizer
        /// The Monado client CrossOver Preview's FEX runner loads; its Wine runs as arm64.
        case monadoArm64 = "monado-arm64"
        case vulkanWine = "vulkan-wine"
        case kosmickrisp, zink
        case uevr = "uevr-injector"

        public var id: String { rawValue }
        public var title: String {
            switch self {
            case .monado: "Monado x86_64 Client"
            case .monadoArm64: "Monado arm64 Client (FEX)"
            case .bridge: "Wine XR Bridge"
            case .dxmt: "DXMT"
            case .xrizer: "Windows xrizer"
            case .vulkanWine: "Vulkan Wine"
            case .kosmickrisp: "KosmicKrisp x86_64"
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
            case .bridge: "threshold-wine-xr"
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
        enum CodingKeys: String, CodingKey {
            case role, id, label, fex
            case runnerBuild = "runner_build"
            case buildTag = "build_tag"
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

    private func run(_ args: [String]) async throws -> Data {
        guard let script = Bundle.module.url(forResource: "notproton_components", withExtension: "py",
                                              subdirectory: "PackageManager") else {
            throw ReleaseError.invalid("The Windows XR component manager is missing from this app build.")
        }
        let result = try await ProcessCommandRunner().run("/usr/bin/python3",
            arguments: ["-B", script.path, "--root", root.path] + args, timeout: 180)
        guard result.succeeded else {
            throw ReleaseError.invalid(result.timedOut ? "The Windows XR component operation timed out." : result.combinedOutput)
        }
        return Data(result.standardOutput.utf8)
    }
}
