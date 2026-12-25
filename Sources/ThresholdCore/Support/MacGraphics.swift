import Foundation

/// Which Vulkan driver this Mac can use.
///
/// The VR service draws with Vulkan. KosmicKrisp needs Metal 4, so macOS 26. Older Macs use the unmodified
/// MoltenVK that comes with Monado, which can't run games that need KosmicKrisp themselves: Windows games
/// on Vulkan or OpenGL, and the Linux and Android versions of games.
public enum MacGraphics {
    public static let requirement = "It needs macOS 26 or later."

    /// `THRESHOLD_XR_MACOS_VERSION` tries an older version's behaviour on a newer Mac.
    public static let runsKosmicKrisp = runsKosmicKrisp(
        major: ProcessInfo.processInfo.environment["THRESHOLD_XR_MACOS_VERSION"].flatMap { Int($0.prefix { $0 != "." }) }
            ?? ProcessInfo.processInfo.operatingSystemVersion.majorVersion)

    /// An app built with an earlier SDK is told macOS 26 is 16. No release has a number in between.
    static func runsKosmicKrisp(major: Int) -> Bool { major >= 16 }

    /// Whether the VR service still uses that MoltenVK although macOS, updated since, can run KosmicKrisp.
    static func isOutdated(serviceEnvironment: [String: String], runtimeManifest: String, runsKosmicKrisp: Bool = runsKosmicKrisp) -> Bool {
        guard runsKosmicKrisp, let driver = serviceEnvironment["VK_DRIVER_FILES"] else { return false }
        return FileProbe.resolved(URL(fileURLWithPath: driver)) == FileProbe.resolved(moltenVK(besideRuntime: runtimeManifest))
    }

    /// The MoltenVK that ships with the Monado this runtime manifest (`share/openxr/1/…`) belongs to.
    static func moltenVK(besideRuntime manifest: String) -> URL {
        URL(fileURLWithPath: manifest).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "vulkan/icd.d/MoltenVK_icd.json")
    }
}
