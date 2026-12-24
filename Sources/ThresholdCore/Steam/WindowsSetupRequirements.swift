import Foundation

/// Passive checks used on first launch and when reopening Windows setup.
public struct WindowsSetupRequirements: Sendable, Equatable {
    public let crossOverFound: Bool
    public let rosettaReceiptFound: Bool?
    public let notProtonConfigured: Bool
    public var developerToolsFound = true

    public static func check(context: DiscoveryContext, registeredCrossOver: URL? = nil,
                             runner: any CommandRunning = ProcessCommandRunner()) async -> Self {
        let crossOver = registeredCrossOver.map(FileProbe.isDirectory) == true ||
            [context.system("/Applications/CrossOver.app"), context.home("Applications/CrossOver.app")]
                .contains(where: FileProbe.isDirectory)
        let notProton = NotProtonPluginInstaller(context: context).isNotProtonConfigured
        let receipt = try? await runner.run("/usr/sbin/pkgutil", "--pkg-info", "com.apple.pkg.RosettaUpdateAuto")
        let hasReceipt = receipt.flatMap { result in
            result.timedOut ? nil : result.succeeded
        }
        return Self(crossOverFound: crossOver, rosettaReceiptFound: hasReceipt, notProtonConfigured: notProton,
                    developerToolsFound: await DeveloperTools.isInstalled(runner: runner))
    }
}
