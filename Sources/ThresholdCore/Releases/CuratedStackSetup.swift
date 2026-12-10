import Foundation

/// Installs and activates a published stack in one operation (design §5.9).
///
/// Every component is downloaded and verified first; nothing is activated unless the
/// whole stack installed. Activation records the previous configuration, so the switch
/// can be rolled back with `StackActivation.rollback()`. Single-component installs and
/// **Developer → Install Stack from File…** keep their install-only behaviour.
public struct CuratedStackSetup: Sendable {
    public struct Outcome: Sendable {
        public var receipt: StackActivation.Receipt
        public var installed: InstalledReleaseStack
        /// False when the same stack was already installed and only activated.
        public var downloaded: Bool
        /// A Threshold XR NotProton plugin from an earlier stack is still installed. It was
        /// built for that stack's Monado, so Windows games need a new composition.
        public var windowsPluginNeedsRebuild: Bool
        /// True when the Windows NotProton plugin was automatically composed and installed with the stack.
        public var windowsPluginUpdated: Bool = false
    }

    private let context: DiscoveryContext
    private let installer: ReleaseInstaller
    private let activation: StackActivation

    public init(context: DiscoveryContext, installer: ReleaseInstaller, activation: StackActivation) {
        self.context = context
        self.installer = installer
        self.activation = activation
    }

    public func installAndActivate(
        _ published: PublishedStack,
        autoComposeWindowsPlugin: Bool = false,
        uevr: URL? = nil
    ) async throws -> Outcome {
        let stack = published.stack
        try stack.validate()
        var downloaded = false
        let installed: InstalledReleaseStack
        if let existing = await installer.installedStacks().first(where: { $0.id == stack.id }) {
            guard existing.stack.releases.sorted(by: Self.order) == stack.releases.sorted(by: Self.order) else {
                throw ReleaseError.invalid("A different stack named \(stack.id) is already installed. Published stacks are never replaced, so this release cannot be used.")
            }
            installed = existing
        } else {
            installed = try await installer.install(stack)
            downloaded = true
        }
        let notProton = NotProtonPluginInstaller(context: context)
        var composition: URL?
        if autoComposeWindowsPlugin && notProton.isNotProtonConfigured {
            let store = NotProtonComponentStore(context: context)
            let components = await installer.installedComponents()
            composition = (try? await store.autoCompose(stack: installed.stack, installed: components, uevr: uevr))?.composition
        }
        let receipt = try await activation.activate(release: installed, composition: composition)
        return Outcome(receipt: receipt, installed: installed, downloaded: downloaded,
                       windowsPluginNeedsRebuild: composition == nil && notProton.isPluginInstalled,
                       windowsPluginUpdated: composition != nil)
    }

    private static func order(_ a: ReleaseStack.Pin, _ b: ReleaseStack.Pin) -> Bool { a.component < b.component }
}
