import AppKit
import SwiftUI
import ThresholdCore

/// Developer aid: `threshold-xr --snapshot <dir> [--appearance dark|light]
/// [--snapshot-width N] [--snapshot-height N]`
/// renders each screen to PNG from inside the app's own process (no Screen
/// Recording permission needed), then quits. Used for documentation and for
/// checking layouts without a display session.
@MainActor
enum DebugSnapshot {
    static var outputDirectory: URL? {
        let args = CommandLine.arguments
        guard let index = args.firstIndex(of: "--snapshot"), index + 1 < args.count else { return nil }
        return URL(fileURLWithPath: args[index + 1])
    }

    static var onlyWindowsRequirements: Bool {
        outputDirectory != nil && CommandLine.arguments.contains("--snapshot-windows-requirements")
    }

    static var onlyNativeGames: Bool {
        outputDirectory != nil && CommandLine.arguments.contains("--snapshot-native-games")
    }

    static var onlySetupAssistant: Bool {
        outputDirectory != nil && CommandLine.arguments.contains("--snapshot-setup")
    }

    /// These read files only, so the app's services are not started for them.
    static var withoutServices: Bool { onlyWindowsRequirements || onlyNativeGames || onlySetupAssistant }

    static var appearanceName: NSAppearance.Name {
        let args = CommandLine.arguments
        if let index = args.firstIndex(of: "--appearance"), index + 1 < args.count, args[index + 1] == "dark" {
            return .darkAqua
        }
        return .aqua
    }

    static func run(model: AppModel, to directory: URL) async {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let suffix = appearanceName == .darkAqua ? "-dark" : ""
        if onlyWindowsRequirements {
            let host = NSHostingView(rootView: WindowsRequirementsView(context: model.context))
            host.frame = NSRect(origin: .zero, size: WindowsRequirementsView.panelSize)
            let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
            window.appearance = NSAppearance(named: appearanceName)
            window.contentView = host
            window.orderBack(nil)
            window.alphaValue = 0.01
            try? await Task.sleep(for: .milliseconds(700))
            host.layoutSubtreeIfNeeded()
            if let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
                host.cacheDisplay(in: host.bounds, to: rep)
                if let data = rep.representation(using: .png, properties: [:]) {
                    try? data.write(to: directory.appending(path: "windows-requirements\(suffix).png"))
                }
            }
            window.orderOut(nil)
            NSApp.terminate(nil)
            return
        }
        if onlySetupAssistant {
            // The assistant's own task reads status (passively) and checks GitHub for the recommended stack.
            let savedWindows = model.preferences.wantsWindowsGames
            if CommandLine.arguments.contains("--windows") { model.wantsWindowsGames = true }
            let host = NSHostingView(rootView: SetupAssistantView().environment(model))
            host.frame = NSRect(origin: .zero, size: SetupAssistantView.panelSize)
            let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
            window.appearance = NSAppearance(named: appearanceName)
            window.contentView = host
            window.orderBack(nil)
            window.alphaValue = 0.01
            try? await Task.sleep(for: .seconds(6))
            host.layoutSubtreeIfNeeded()
            if let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
                host.cacheDisplay(in: host.bounds, to: rep)
                try? rep.representation(using: .png, properties: [:])?.write(to: directory.appending(path: "setup-assistant\(suffix).png"))
            }
            // Terminating skips defers, so restore the preference first.
            model.preferences.wantsWindowsGames = savedWindows
            window.orderOut(nil)
            NSApp.terminate(nil)
            return
        }
        if onlyNativeGames {
            await model.discoverComponents()
            func save(_ view: some View, _ size: NSSize, _ name: String, wait: Duration = .milliseconds(900)) async {
                let host = NSHostingView(rootView: view.environment(model))
                host.frame = NSRect(origin: .zero, size: size)
                let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
                window.appearance = NSAppearance(named: appearanceName)
                window.contentView = host
                window.orderBack(nil)
                window.alphaValue = 0.01
                try? await Task.sleep(for: wait)
                host.layoutSubtreeIfNeeded()
                if let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
                    host.cacheDisplay(in: host.bounds, to: rep)
                    try? rep.representation(using: .png, properties: [:])?.write(to: directory.appending(path: "\(name)\(suffix).png"))
                }
                window.orderOut(nil)
            }
            await save(ApplicationsView(), NSSize(width: 1000, height: 3600), "native-applications", wait: .seconds(3))
            for source in ApplicationCatalog.Source.allCases where model.showsApplications(from: source) {
                await save(SnapshotRoot(item: .applicationsFrom(source)), NSSize(width: 1080, height: 720), "applications-\(source.rawValue)")
            }
            for setup in model.launchTargets.compactMap(\.gameSetup) {
                await save(GameSetupView(setup: setup), GameSetupView.panelSize, "game-setup-\(setup.recipe.id)", wait: .seconds(3))
            }
            for version in model.launchTargets.compactMap(\.steamVersion) {
                await save(SteamVersionView(setup: version), SteamVersionView.panelSize, "steam-version-\(version.game.steamAppID)", wait: .seconds(3))
            }
            for game in model.launchTargets.compactMap(\.nativeGame) {
                await save(NativeGameSettingsView(game: game), NSSize(width: 520, height: 900), "native-settings-\(game.id)")
            }
            NSApp.terminate(nil)
            return
        }
        // Wait for status and component discovery.
        for _ in 0..<100 where model.monado == nil || model.components.isEmpty {
            try? await Task.sleep(for: .milliseconds(100))
        }
        if CommandLine.arguments.contains("--snapshot-github-builds") {
            await model.buildCatalogue.refresh(installer: model.releaseInstaller)
            let host = NSHostingView(rootView: GitHubBuildsView().environment(model))
            host.frame = NSRect(x: 0, y: 0, width: 740, height: 660)
            let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
            window.appearance = NSAppearance(named: appearanceName)
            window.contentView = host
            window.orderBack(nil)
            window.alphaValue = 0.01
            try? await Task.sleep(for: .milliseconds(700))
            host.layoutSubtreeIfNeeded()
            if let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
                host.cacheDisplay(in: host.bounds, to: rep)
                if let data = rep.representation(using: .png, properties: [:]) {
                    try? data.write(to: directory.appending(path: "github-builds\(suffix).png"))
                }
            }
            window.orderOut(nil)
            NSApp.terminate(nil)
            return
        }
        if CommandLine.arguments.contains("--snapshot-steam-bridge") || CommandLine.arguments.contains("--snapshot-wine-setup") || CommandLine.arguments.contains("--snapshot-wine-setup-bridge") {
            let bridge = CommandLine.arguments.contains("--snapshot-wine-setup-bridge")
            let guided = CommandLine.arguments.contains("--snapshot-wine-setup") || bridge
            if guided, let index = CommandLine.arguments.firstIndex(of: "--wine-kit-folder"), index + 1 < CommandLine.arguments.count {
                model.wineSetup = WineSetupController(root: directory.appending(path: "packages"))
                model.wineSetup.sourceFolder = URL(fileURLWithPath: CommandLine.arguments[index + 1])
                await model.wineSetup.prepare()
            }
            let root = guided ? AnyView(WineSetupView(addBridge: bridge).environment(model)) : AnyView(SteamBridgeBuildView().environment(model))
            let host = NSHostingView(rootView: root)
            host.frame = NSRect(x: 0, y: 0, width: guided ? 820 : 780, height: 760)
            let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
            window.appearance = NSAppearance(named: appearanceName)
            window.contentView = host
            window.orderBack(nil)
            window.alphaValue = 0.01
            try? await Task.sleep(for: .milliseconds(700))
            host.layoutSubtreeIfNeeded()
            if let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
                host.cacheDisplay(in: host.bounds, to: rep)
                if let data = rep.representation(using: .png, properties: [:]) {
                    let name = bridge ? "wine-setup-bridge" : (guided ? "wine-setup" : "steam-bridge")
                    try? data.write(to: directory.appending(path: "\(name)\(suffix).png"))
                }
            }
            window.orderOut(nil)
            NSApp.terminate(nil)
            return
        }
        let widthIndex = CommandLine.arguments.firstIndex(of: "--snapshot-width")
        let requestedWidth = widthIndex.flatMap { index in
            index + 1 < CommandLine.arguments.count ? Double(CommandLine.arguments[index + 1]) : nil
        }
        let snapshotWidth = max(860, requestedWidth ?? 1120)
        let heightIndex = CommandLine.arguments.firstIndex(of: "--snapshot-height")
        let snapshotHeight = max(600, heightIndex.flatMap { index in
            index + 1 < CommandLine.arguments.count ? Double(CommandLine.arguments[index + 1]) : nil
        } ?? 780)
        for item in SidebarItem.allCases where item.applicationSource.map(model.showsApplications(from:)) ?? true {
            let root = SnapshotRoot(item: item).environment(model)
            let host = NSHostingView(rootView: root)
            host.frame = NSRect(x: 0, y: 0, width: snapshotWidth, height: snapshotHeight)
            let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
            window.appearance = NSAppearance(named: appearanceName)
            window.contentView = host
            window.orderBack(nil)
            window.alphaValue = 0.01
            try? await Task.sleep(for: .milliseconds(700))
            host.layoutSubtreeIfNeeded()
            guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { continue }
            host.cacheDisplay(in: host.bounds, to: rep)
            if let data = rep.representation(using: .png, properties: [:]) {
                try? data.write(to: directory.appending(path: "\(item.rawValue)\(suffix).png"))
            }
            window.orderOut(nil)
        }
        NSApp.terminate(nil)
    }
}

private struct SnapshotRoot: View {
    @State private var selection: SidebarItem

    init(item: SidebarItem) {
        _selection = State(initialValue: item)
    }

    var body: some View {
        NavigationSplitView {
            SidebarList(selection: $selection)
                .navigationSplitViewColumnWidth(200)
        } detail: {
            SidebarDetail(selection: $selection)
        }
    }
}
