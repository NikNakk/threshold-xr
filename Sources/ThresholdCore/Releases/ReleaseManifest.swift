import Foundation
import CryptoKit

public enum ReleaseError: Error, LocalizedError, Sendable {
    case invalid(String)
    public var errorDescription: String? {
        switch self { case .invalid(let message): message }
    }
}

/// The allowlist is independent of data downloaded from a release.
public enum ReleaseRepository {
    public static let repositories = [
        "threshold-runtime": "NikNakk/threshold-runtime",
        "monado": "NikNakk/monado", "kosmickrisp": "NikNakk/mesa",
        "xrizer": "NikNakk/xrizer", "klepton": "NikNakk/Klepton",
        "dxmt": "NikNakk/dxmt", "wine": "NikNakk/wine-crossover",
        "macos-wine-xr": "NikNakk/macos-wine-xr", // existing private stacks
        "threshold-wine-xr": "NikNakk/threshold-wine-xr",
    ]

    static func token(_ value: String) -> Bool {
        !value.isEmpty && value.count <= 160 && value != "." && value != ".." &&
        value.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) ||
            (97...122).contains($0) || [45, 46, 95].contains($0) }
    }

    public static func digest(_ bytes: Data) -> String {
        SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    static func isDigest(_ value: String) -> Bool {
        value.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    public static func assetURL(repository: String, tag: String, name: String) throws -> URL {
        guard repositories.values.contains(repository), token(tag), token(name) else {
            throw ReleaseError.invalid("Unsupported repository, tag or asset name.")
        }
        return URL(string: "https://github.com/\(repository)/releases/download/\(tag)/\(name)")!
    }
}

public struct ReleaseStack: Codable, Sendable {
    public var schema: String
    public var id: String
    public var channel: String
    public var releases: [Pin]
    /// Hardware evidence recorded by `release/make-stack.py`; required for published stable stacks.
    public var verified: Verified? = nil

    public struct Verified: Codable, Sendable, Equatable {
        public var evidence: String?
        public var date: String?
    }

    /// The Windows side a stack was tested with. Runners are not pinned in the stack:
    /// users bring their own CrossOver and NotProton. Below the minimum is unsupported;
    /// newer than the tested versions is allowed and shown as untested.
    public var windows: WindowsCompatibility? = nil

    public struct Pin: Codable, Sendable, Equatable {
        public var component: String
        public var repository: String
        public var tag: String
        public var manifestSHA256: String
        enum CodingKeys: String, CodingKey {
            case component, repository, tag
            case manifestSHA256 = "manifest_sha256"
        }
    }

    public func validate() throws {
        guard schema == "threshold-xr/stack-1", ReleaseRepository.token(id),
              ["stable", "experimental", "local"].contains(channel), !releases.isEmpty,
              Set(releases.map(\.component)).count == releases.count else {
            throw ReleaseError.invalid("Unsupported or malformed Threshold XR stack.")
        }
        for pin in releases {
            guard ReleaseRepository.repositories[pin.component] == pin.repository,
                  ReleaseRepository.token(pin.tag), pin.tag.hasPrefix("threshold-"),
                  ReleaseRepository.isDigest(pin.manifestSHA256) else {
                throw ReleaseError.invalid("Invalid release pin for \(pin.component).")
            }
        }
        try windows?.validate()
    }
}

public struct WindowsCompatibility: Codable, Sendable, Equatable {
    public struct Minimum: Codable, Sendable, Equatable {
        public var crossover: String?
        public var notproton: String?
    }

    /// One tested runner. `runner` is `crossover` (with the NotProton version it ran under,
    /// for Steam Play) or `wine` (open-source Wine, for standalone applications).
    public struct Tested: Codable, Sendable, Equatable {
        public var runner: String
        public var version: String
        public var notproton: String?
    }

    public var minimum: Minimum
    public var tested: [Tested]

    public func validate() throws {
        let versions = [minimum.crossover, minimum.notproton].compactMap { $0 }
            + tested.flatMap { [$0.version] + ($0.notproton.map { [$0] } ?? []) }
        guard versions.allSatisfy(ReleaseRepository.token),
              tested.allSatisfy({ ["crossover", "wine"].contains($0.runner) && ($0.runner == "crossover" || $0.notproton == nil) }) else {
            throw ReleaseError.invalid("The stack's Windows compatibility information is malformed.")
        }
    }

    /// Compares the leading numeric parts of dotted versions: `27.0.0.41303-fex` ≥ `26.3.0.39832`.
    public static func isAtLeast(_ version: String, _ minimum: String) -> Bool {
        func numbers(_ value: String) -> [Int] {
            var result: [Int] = []
            for part in value.split(whereSeparator: { $0 == "." || $0 == "-" }) {
                guard let number = Int(part) else { break }
                result.append(number)
            }
            return result
        }
        let (a, b) = (numbers(version), numbers(minimum))
        for index in 0..<max(a.count, b.count) {
            let (x, y) = (index < a.count ? a[index] : 0, index < b.count ? b[index] : 0)
            if x != y { return x > y }
        }
        return true
    }
}

public struct ComponentRelease: Codable, Sendable {
    public var schema: String
    public var component: String
    public var version: String
    public var repository: String
    public var commit: String
    public var built: String
    public var workflowRun: String
    public var provides: [String: String]
    public var artifacts: [Artifact]

    enum CodingKeys: String, CodingKey {
        case schema, component, version, repository, commit, built, provides, artifacts
        case workflowRun = "workflow_run"
    }

    public struct Artifact: Codable, Sendable {
        public var name: String
        public var platform: String
        public var sha256: String
        public var size: Int64
        public var role: String
    }

    public func validate(pin: ReleaseStack.Pin) throws {
        guard schema == "threshold-xr/release-1", component == pin.component,
              repository == pin.repository, ReleaseRepository.token(version),
              pin.tag == "threshold-" + version,
              commit.count == 40, commit.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              ISO8601DateFormatter().date(from: built) != nil,
              workflowRun.hasPrefix("https://github.com/\(repository)/actions/runs/"),
              !artifacts.isEmpty,
              Set(artifacts.map(\.platform)).count == artifacts.count,
              Set(artifacts.map(\.name)).count == artifacts.count else {
            throw ReleaseError.invalid("Release identity or provenance does not match its stack pin.")
        }
        for artifact in artifacts {
            guard ["macos-arm64", "macos-x86_64", "windows-x86_64"].contains(artifact.platform),
                  artifact.name == "\(component)-\(version)-\(artifact.platform).tar.xz",
                  ReleaseRepository.isDigest(artifact.sha256), artifact.size > 0,
                  artifact.size <= 8 * 1024 * 1024 * 1024, !artifact.role.isEmpty else {
                throw ReleaseError.invalid("Invalid artifact in \(component) release.")
            }
        }
        let requiredPlatforms: [String: Set<String>] = [
            "threshold-runtime": ["macos-arm64"],
            "monado": ["macos-arm64", "macos-x86_64"], "kosmickrisp": ["macos-arm64"],
            "xrizer": ["macos-arm64", "windows-x86_64"], "klepton": ["macos-arm64"],
            "dxmt": ["macos-x86_64", "windows-x86_64"], "wine": ["macos-x86_64"],
            "macos-wine-xr": ["macos-arm64", "windows-x86_64"],
            "threshold-wine-xr": ["macos-x86_64", "windows-x86_64"],
        ]
        // The arm64 Unix halves CrossOver Preview's FEX runner loads, and KosmicKrisp's Windows
        // Mesa with Zink and its x86_64 driver for Wine under Rosetta. Older releases have none.
        let optionalPlatforms: [String: Set<String>] = [
            "dxmt": ["macos-arm64"], "threshold-wine-xr": ["macos-arm64"], "kosmickrisp": ["windows-x86_64", "macos-x86_64"],
        ]
        let platforms = Set(artifacts.map(\.platform))
        guard let required = requiredPlatforms[component], required.isSubset(of: platforms),
              platforms.isSubset(of: required.union(optionalPlatforms[component] ?? [])) else {
            throw ReleaseError.invalid("The release is missing required platforms for \(component).")
        }
        if component == "threshold-runtime" {
            guard provides["android_host"] == "bin/quest_host", provides["linux_host"] == "bin/alyx_host",
                  provides["apk_backed"] == "1", artifacts.contains(where: { $0.role == "native-hosts" }) else {
                throw ReleaseError.invalid("The native runtime release must provide both hosts and APK-backed loading.")
            }
        }
        if component == "threshold-wine-xr" {
            guard provides["integration"] == "windows-steam",
                  artifacts.contains(where: { $0.platform == "macos-x86_64" && $0.role == "wine-unix" }),
                  artifacts.contains(where: { $0.platform == "windows-x86_64" && $0.role == "wine-dlls" }) else {
                throw ReleaseError.invalid("The public Wine XR release must contain both Windows Steam bridge halves.")
            }
        }
        if component == "monado" {
            guard provides["build_tag"]?.isEmpty == false,
                  artifacts.contains(where: { $0.platform == "macos-arm64" && $0.role == "service" }),
                  artifacts.contains(where: { $0.platform == "macos-x86_64" && $0.role == "wine-client" }) else {
                throw ReleaseError.invalid("Monado requires both architectures from the same build tag.")
            }
        }
    }
}
