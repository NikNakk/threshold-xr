import AppKit
import SwiftUI

@main
struct ThresholdXRApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var model = AppModel()

    private static func repository(_ path: String) -> URL {
        URL(string: "https://github.com/NikNakk/threshold-xr/\(path)")!
    }

    var body: some Scene {
        Window("Threshold XR", id: "main") {
            ContentView()
                .environment(model)
                .frame(minWidth: 860, minHeight: 560)
                .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.willSleepNotification)) { _ in
                    model.headsetMediaKeys.setSuspended(true)
                    model.headsetAudio.setSleeping(true)
                }
                .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)) { _ in
                    model.headsetMediaKeys.setSuspended(false)
                    model.headsetAudio.setSleeping(false)
                    Task { await model.refreshStatus() }
                }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                    if !DebugSnapshot.withoutServices { model.headsetMediaKeys.refreshPermission() }
                }
                .task {
                    if !DebugSnapshot.withoutServices {
                        appDelegate.onTerminate = { [model] in
                            model.headsetMediaKeys.stop()
                            model.headsetAudio.shutdown()
                        }
                        model.start()
                    }
                    if let directory = DebugSnapshot.outputDirectory {
                        await DebugSnapshot.run(model: model, to: directory)
                    }
                }
        }
        .defaultSize(width: 1080, height: 720)
        .commands {
            CommandGroup(after: .toolbar) {
                Button("Refresh") {
                    Task {
                        await model.refreshStatus()
                        await model.discoverComponents()
                    }
                }
                .keyboardShortcut("r", modifiers: .command)
            }
            CommandGroup(replacing: .help) {
                Link("Getting Started", destination: Self.repository("blob/main/docs/getting-started.md"))
                Link("Tested Games", destination: Self.repository("blob/main/docs/tested-games.md"))
                Link("Report a Problem…", destination: Self.repository("issues"))
                // Only the packaged app has it.
                if let licences = Bundle.main.url(forResource: "Licences", withExtension: "txt") {
                    Divider()
                    Button("Licences") { NSWorkspace.shared.open(licences) }
                }
            }
        }
    }
}

/// Quitting Threshold XR deliberately does nothing to Monado: the runtime is
/// owned by launchd and keeps serving applications after the app exits.
final class AppDelegate: NSObject, NSApplicationDelegate {
    var onTerminate: (() -> Void)?

    func applicationWillTerminate(_ notification: Notification) { onTerminate?() }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Built as a plain SwiftPM executable during development, the process
        // would otherwise start as a background app without a Dock icon.
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}
