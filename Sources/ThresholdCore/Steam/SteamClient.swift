import AppKit
import Foundation

/// The Steam app itself. Steam reads its tools and its record of which game uses which only when it starts,
/// and writes that record when it quits, so both can only be changed while it is closed.
public protocol SteamClientControlling: Sendable {
    var isRunning: Bool { get }
    /// Asks Steam to quit, as its own menu does, and waits until it has.
    func quit() async throws
    /// Opens Steam at a game's page.
    func open(appID: UInt32)
}

public struct SteamClient: SteamClientControlling {
    public init() {}
    static let quitTimeout: TimeInterval = 60

    public var isRunning: Bool { ProcessTable.isRunning(named: SteamLauncher.clientProcessName) }

    public func quit() async throws {
        guard isRunning else { return }
        let apps = NSWorkspace.shared.runningApplications.filter {
            $0.executableURL?.lastPathComponent == SteamLauncher.clientProcessName
        }
        for app in apps { _ = app.terminate() }
        let deadline = Date().addingTimeInterval(Self.quitTimeout)
        while Date() < deadline {
            if !isRunning {
                // It saves its settings on the way out.
                try await Task.sleep(for: .seconds(1))
                return
            }
            try await Task.sleep(for: .milliseconds(500))
        }
        throw ReleaseError.invalid("Steam didn't quit, so nothing was changed. Quit Steam, then try again.")
    }

    public func open(appID: UInt32) {
        NSWorkspace.shared.open(URL(string: "steam://nav/games/details/\(appID)")!)
    }
}
