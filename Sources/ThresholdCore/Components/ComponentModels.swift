import Foundation

/// Stable identifiers for managed components. Raw values are persisted (path
/// overrides) and will be used as keys in the future installer manifest.
public enum ComponentID: String, Sendable, CaseIterable, Codable, Identifiable {
    case monado
    case openXRLoader = "openxr-loader"
    case xrizer
    case dxmt
    case kosmicKrisp = "kosmickrisp"
    case wine
    case wineXR = "wine-xr"
    case alyxHost = "alyx-host"
    case questHost = "quest-host"
    case nativeXR = "native-xr"
    case thresholdHome = "threshold-home"

    public var id: String { rawValue }

    /// The release catalogue key for this component, when one exists.
    public var releaseComponent: String? {
        switch self {
        case .monado, .xrizer, .dxmt, .kosmicKrisp, .wine: return rawValue
        case .wineXR: return "threshold-wine-xr"
        case .alyxHost, .questHost: return "threshold-runtime"
        case .openXRLoader, .nativeXR, .thresholdHome: return nil
        }
    }

    public var displayName: String {
        switch self {
        case .monado: return "Monado"
        case .openXRLoader: return "OpenXR Loader"
        case .xrizer: return "xrizer"
        case .dxmt: return "DXMT"
        case .kosmicKrisp: return "KosmicKrisp"
        case .wine: return "Wine"
        case .wineXR: return "Wine XR Integration"
        case .alyxHost: return "Native Alyx Host"
        case .questHost: return "Quest Host"
        case .nativeXR: return "Native Games"
        case .thresholdHome: return "Threshold Home"
        }
    }

    public var role: ComponentRole {
        switch self {
        case .monado: return .runtime
        case .openXRLoader: return .loader
        case .xrizer: return .openVRTranslation
        case .dxmt: return .graphicsTranslation
        case .kosmicKrisp: return .vulkanDriver
        case .wine: return .compatibilityLayer
        case .wineXR: return .integration
        case .alyxHost, .questHost, .nativeXR: return .applicationHost
        case .thresholdHome: return .immersiveShell
        }
    }

    public var summary: String {
        switch self {
        case .monado: return "OpenXR runtime, compositor and headset drivers."
        case .openXRLoader: return "Khronos loader that applications use to find the active runtime."
        case .xrizer: return "OpenVR-to-OpenXR translation, used natively by Alyx and inside Wine."
        case .dxmt: return "Direct3D 10/11 to Metal translation, installed into a Wine runtime."
        case .kosmicKrisp: return "Mesa Vulkan driver for Metal, selected by Vulkan ICD manifest."
        case .wine: return "CrossOver-based Wine runtimes for Windows applications."
        case .wineXR: return "Windows XR bridge for NotProton and standalone Wine setups."
        case .alyxHost: return "Native ARM64 Half-Life: Alyx host and launchers."
        case .questHost: return "Experimental Android/Quest OpenXR application host."
        case .nativeXR: return "Experimental: plays Mac versions of some Unreal Engine games in the headset."
        case .thresholdHome: return "Immersive SwiftXR home environment (currently SwiftXR Shell)."
        }
    }

    /// Hint shown next to the path override field.
    public var overrideHint: String {
        switch self {
        case .monado: return "Monado install prefix or monado-service path"
        case .openXRLoader: return "libopenxr_loader.dylib"
        case .xrizer: return "libxrizer.dylib (native build)"
        case .dxmt: return "Wine runtime containing DXMT, or DXMT install directory"
        case .kosmicKrisp: return "KosmicKrisp ICD .json or libvulkan_kosmickrisp.dylib"
        case .wine: return "Wine runtime directory (containing bin/wine)"
        case .wineXR: return "Threshold Wine XR checkout"
        case .alyxHost: return "alyx-native workspace"
        case .questHost: return "threshold-runtime android directory"
        case .nativeXR: return "Native games package (a folder with native-xr.json)"
        case .thresholdHome: return "SwiftXR Shell.app or swiftxr-shell executable"
        }
    }
}

/// What a component does. Not every component is an application: DXMT is
/// installed into Wine, KosmicKrisp is chosen by a Vulkan ICD manifest and
/// xrizer is loaded as an OpenVR runtime library.
public enum ComponentRole: String, Sendable, Codable {
    case runtime = "OpenXR runtime"
    case loader = "Loader"
    case openVRTranslation = "OpenVR translation"
    case graphicsTranslation = "Graphics translation"
    case vulkanDriver = "Vulkan driver"
    case compatibilityLayer = "Compatibility layer"
    case integration = "Integration"
    case applicationHost = "Application host"
    case immersiveShell = "Immersive shell"
}

public enum ArtifactKind: String, Sendable, Codable {
    case executable, library, manifest, bundle, directory, sourceCheckout, launcher, configuration
}

/// How an artifact's location was found, so users can tell an explicit
/// override from a guess.
public enum ArtifactSource: String, Sendable, Codable {
    case userOverride = "Override"
    case environment = "Environment"
    case launchAgent = "LaunchAgent"
    case launchProfile = "Launch profile"
    case registration = "Registration"
    case knownLocation = "Known location"
    case workspace = "Developer workspace"
}

/// One file or directory that makes up part of a component.
public struct DetectedArtifact: Sendable, Equatable, Hashable, Identifiable {
    public var id: String { "\(role)|\(path)" }
    public var role: String
    public var kind: ArtifactKind
    public var path: String
    public var exists: Bool
    public var source: ArtifactSource
    public var version: String?
    public var detail: String?

    public init(role: String, kind: ArtifactKind, url: URL, source: ArtifactSource, version: String? = nil, detail: String? = nil) {
        self.role = role
        self.kind = kind
        self.path = url.path
        self.exists = FileProbe.exists(url)
        self.source = source
        self.version = version
        self.detail = detail
    }
}

public enum DetectionState: String, Sendable, Codable, Comparable {
    case detected = "Detected"
    case partial = "Incomplete"
    case notFound = "Not found"

    private var order: Int {
        switch self { case .detected: 0; case .partial: 1; case .notFound: 2 }
    }

    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.order < rhs.order }
}

/// A remark about a component. Warnings describe problems the user may need
/// to act on; info notes explain how the component is used.
public struct ComponentNote: Sendable, Equatable, Hashable, ExpressibleByStringInterpolation {
    public enum Severity: Sendable, Equatable, Hashable { case info, warning }
    public var severity: Severity
    public var text: String

    public init(_ severity: Severity, _ text: String) {
        self.severity = severity
        self.text = text
    }

    public init(stringLiteral value: String) { self.init(.info, value) }

    public static func warning(_ text: String) -> ComponentNote { ComponentNote(.warning, text) }
}

public struct ComponentStatus: Sendable, Equatable, Identifiable {
    public var id: ComponentID
    public var state: DetectionState
    public var version: String?
    /// The main location to show for the component.
    public var location: String?
    public var artifacts: [DetectedArtifact]
    public var notes: [ComponentNote]
    public var source: GitCheckoutInfo?

    public init(
        id: ComponentID,
        state: DetectionState,
        version: String? = nil,
        location: String? = nil,
        artifacts: [DetectedArtifact] = [],
        notes: [ComponentNote] = [],
        source: GitCheckoutInfo? = nil
    ) {
        self.id = id
        self.state = state
        self.version = version
        self.location = location
        self.artifacts = artifacts
        self.notes = notes
        self.source = source
    }
}

/// A reference to a component that the user maintains outside Threshold XR's stores.
public struct ExternalComponentRegistration: Codable, Sendable, Equatable, Identifiable {
    public let component: ComponentID
    public let path: String
    public let version: String?

    public var id: String { "\(component.rawValue):\(path)" }
    public var isAvailable: Bool { FileProbe.exists(URL(fileURLWithPath: path)) }

    /// Records the detected version and canonical location. It does not copy the build.
    public init?(detected: ComponentStatus, context: DiscoveryContext) {
        guard detected.state != .notFound, let path = detected.location, path.hasPrefix("/") else { return nil }
        let hasBuild = detected.artifacts.contains { artifact in
            artifact.exists && [.executable, .library, .bundle, .launcher].contains(artifact.kind)
        }
        guard detected.state == .detected || hasBuild else { return nil }
        let detectedURL = URL(fileURLWithPath: path).standardizedFileURL
        let location = FileProbe.resolved(detectedURL)
        let storeRoots = [
            ReleaseInstaller.defaultRoot(home: context.homeDirectory),
            LocalPackageManager.defaultRoot(home: context.homeDirectory),
        ]
        let managedPaths = storeRoots.flatMap { [$0.standardizedFileURL.path, FileProbe.resolved($0).path] }
        guard FileProbe.exists(location), !managedPaths.contains(where: { root in
            [detectedURL.path, location.path].contains { $0 == root || $0.hasPrefix(root + "/") }
        }) else { return nil }
        self.component = detected.id
        self.path = location.path
        self.version = detected.version
    }
}
