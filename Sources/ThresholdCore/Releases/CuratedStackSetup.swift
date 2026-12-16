import Foundation

/// Installs and activates a published stack in one operation (design §5.9).
///
/// Every component is downloaded and verified first; nothing is activated unless the
/// whole stack installed. Activation records the previous configuration, so the switch
/// can be rolled back with `StackActivation.rollback()`. Single-component installs and
/// **Developer → Install Stack from Manifest…** keep their install-only behaviour.
public struct CuratedStackSetup: Sendable {
    public struct Outcome: Sendable {
        public var receipt: StackActivation.Receipt
        public var installed: InstalledReleaseStack
        /// False when the same stack was already installed and only activated.
        public var downloaded: Bool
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
        let receipt = try await activateInstalled(installed, autoComposeWindowsPlugin: autoComposeWindowsPlugin, uevr: uevr)
        return Outcome(receipt: receipt, installed: installed, downloaded: downloaded,
                       windowsPluginUpdated: receipt.composition != nil)
    }

    /// Prepare Windows before touching the running service. A first-time native setup
    /// can proceed while NotProton is unavailable, but an existing plugin must switch too.
    public func activateInstalled(
        _ installed: InstalledReleaseStack, autoComposeWindowsPlugin: Bool, uevr: URL?, requirePlugin: Bool = false
    ) async throws -> StackActivation.Receipt {
        try await installer.restoreMissingInventories(for: installed.stack)
        let plugin = NotProtonPluginInstaller(context: context)
        if requirePlugin && !plugin.isNotProtonConfigured {
            throw ReleaseError.invalid("Configure NotProton before requesting a plugin update.")
        }
        var composition: URL?
        if requirePlugin || plugin.isPluginInstalled || (autoComposeWindowsPlugin && plugin.isNotProtonConfigured) {
            // Composition consumes installed binaries before the activation lock is acquired.
            _ = try LaunchStack.resolve(installed, root: installer.root)
            let store = NotProtonComponentStore(context: context)
            let components = await installer.installedComponents()
            composition = try await store.autoCompose(stack: installed.stack, installed: components, uevr: uevr).composition
        }
        return try await activation.activate(release: installed, composition: composition)
    }

    private static func order(_ a: ReleaseStack.Pin, _ b: ReleaseStack.Pin) -> Bool { a.component < b.component }
}

extension ReleaseStack {
    func trial(replacing pin: Pin) throws -> ReleaseStack {
        try validate()
        guard let index = releases.firstIndex(where: { $0.component == pin.component }) else {
            throw ReleaseError.invalid("The base stack does not include \(pin.component).")
        }
        guard releases[index] != pin else {
            throw ReleaseError.invalid("The base stack already uses \(pin.tag).")
        }
        var trial = self
        trial.releases[index] = pin
        trial.channel = "local"
        trial.verified = nil
        trial.windows?.tested = []
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let digest = ReleaseRepository.digest(try encoder.encode(trial.releases))
        let version = pin.tag.dropFirst("threshold-".count)
        trial.id = "trial-\(pin.component)-\(version.prefix(80))-\(digest.prefix(12))"
        try trial.validate()
        return trial
    }
}

extension CuratedStackSetup {
    /// Keep the trial manifest in memory. Only component payloads enter the install cache.
    public func activateTrial(base: InstalledReleaseStack, replacing pin: ReleaseStack.Pin,
                              updatePlugin: Bool, uevr: URL?) async throws -> StackActivation.Receipt {
        let trial = try base.stack.trial(replacing: pin)
        // activateInstalled fetches missing pins and checks all inventories before switching.
        let installed = InstalledReleaseStack(stack: trial, directory: installer.root)
        return try await activateInstalled(installed, autoComposeWindowsPlugin: updatePlugin, uevr: uevr, requirePlugin: updatePlugin)
    }
}
