import Foundation
import Testing
@testable import ThresholdCore

struct NotProtonComponentStoreTests {
    private func release(_ component: String, _ hash: Character, platforms: [String]) -> InstalledComponentRelease {
        let artifacts = platforms.map {
            ComponentRelease.Artifact(name: "\(component)-\($0).tar.xz", platform: $0,
                                      sha256: String(repeating: "a", count: 64), size: 1, role: "test")
        }
        let manifest = ComponentRelease(schema: "threshold-xr/release-1", component: component, version: "ci-\(hash)",
                                        repository: "NikNakk/\(component)", commit: String(repeating: "a", count: 40),
                                        built: "2026-12-09T10:00:00Z", workflowRun: "https://example.invalid/1",
                                        provides: [:], artifacts: artifacts)
        return InstalledComponentRelease(release: manifest, manifestSHA256: String(repeating: hash, count: 64),
                                         directory: URL(fileURLWithPath: "/releases/\(component)"))
    }

    @Test func stackReleasesFillEachRoleTheyCanServe() {
        let installed = [
            release("monado", "1", platforms: ["macos-arm64", "macos-x86_64"]),
            release("monado", "2", platforms: ["macos-arm64", "macos-x86_64"]),
            release("threshold-wine-xr", "3", platforms: ["macos-arm64", "macos-x86_64", "windows-x86_64"]),
            release("dxmt", "4", platforms: ["macos-x86_64", "windows-x86_64"]),
            // A native-only xrizer release cannot serve the Windows xrizer role.
            release("xrizer", "5", platforms: ["macos-arm64"]),
            release("kosmickrisp", "6", platforms: ["macos-arm64", "windows-x86_64"]),
        ]
        let pins = installed.filter { $0.manifestSHA256.first != "1" }.map {
            ReleaseStack.Pin(component: $0.release.component, repository: $0.release.repository, tag: "t",
                             manifestSHA256: $0.manifestSHA256)
        }
        let stack = ReleaseStack(schema: "threshold-xr/stack-1", id: "stack-experimental-20261209", channel: "experimental",
                                 releases: pins)
        let roles = NotProtonComponentStore.releases(of: stack, installed: installed)
            .map { "\($0.role.rawValue)=\($0.release.manifestSHA256.prefix(1))" }
        // The bridge fixture has no UEVR injector on disk, so the UEVR role stays empty.
        // This KosmicKrisp release has no macos-x86_64 driver, so the x86_64 role stays empty.
        #expect(roles == ["monado=2", "bridge=3", "dxmt=4", "monado-arm64=2", "zink=6"])
        let withDriver = NotProtonComponentStore.releases(
            of: stack, installed: installed.map { $0.release.component == "kosmickrisp"
                ? release("kosmickrisp", "6", platforms: ["macos-arm64", "macos-x86_64", "windows-x86_64"]) : $0 })
        #expect(withDriver.contains { $0.role == .kosmickrisp })
    }

    @Test func uevrComesFromABridgeReleaseThatCarriesTheInjector() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        var bridge = release("threshold-wine-xr", "3", platforms: ["macos-x86_64", "windows-x86_64"])
        bridge.directory = directory
        let stack = ReleaseStack(schema: "threshold-xr/stack-1", id: "s", channel: "experimental",
                                 releases: [.init(component: "threshold-wine-xr", repository: "r", tag: "t",
                                                  manifestSHA256: bridge.manifestSHA256)])
        #expect(!NotProtonComponentStore.releases(of: stack, installed: [bridge]).contains { $0.role == .uevr })
        let injector = directory.appending(path: "windows-x86_64/uevr/mwxr-uevr-inject.exe")
        try FileManager.default.createDirectory(at: injector.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: injector)
        #expect(NotProtonComponentStore.releases(of: stack, installed: [bridge]).contains { $0.role == .uevr })
    }

    @Test func arm64KosmicKrispComesFromAReleaseThatShipsTheLoader() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        var kk = release("kosmickrisp", "6", platforms: ["macos-arm64", "windows-x86_64"])
        kk.directory = directory
        let stack = ReleaseStack(schema: "threshold-xr/stack-1", id: "s", channel: "experimental",
                                 releases: [.init(component: "kosmickrisp", repository: "r", tag: "t",
                                                  manifestSHA256: kk.manifestSHA256)])
        #expect(!NotProtonComponentStore.releases(of: stack, installed: [kk]).contains { $0.role == .kosmickrispArm64 })
        let loader = directory.appending(path: "macos-arm64/lib/libvulkan.1.dylib")
        try FileManager.default.createDirectory(at: loader.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: loader)
        #expect(NotProtonComponentStore.releases(of: stack, installed: [kk]).contains { $0.role == .kosmickrispArm64 })
    }
}
