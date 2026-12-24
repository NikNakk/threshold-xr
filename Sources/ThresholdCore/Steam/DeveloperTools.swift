import Foundation

/// Apple's command line developer tools, or Xcode. The Windows plugin is prepared with their
/// `python3` and `install_name_tool`; the ones in `/usr/bin` are stubs that need them.
public enum DeveloperTools {
    /// Asks `xcode-select` for the selected folder, which never opens Apple's install prompt as the stubs do.
    public static func isInstalled(runner: any CommandRunning = ProcessCommandRunner()) async -> Bool {
        guard let result = try? await runner.run("/usr/bin/xcode-select", "-p"), result.succeeded else { return false }
        let path = result.standardOutput.trimmingCharacters(in: .whitespacesAndNewlines)
        // The selection outlives a deleted Xcode, so check that the folder still has the tools.
        return !path.isEmpty && FileProbe.exists(URL(fileURLWithPath: path).appending(path: "usr/bin/python3"))
    }

    /// Opens Apple's own installer, which asks the user before it downloads anything.
    public static func requestInstall(runner: any CommandRunning = ProcessCommandRunner()) async {
        _ = try? await runner.run("/usr/bin/xcode-select", "--install")
    }
}
