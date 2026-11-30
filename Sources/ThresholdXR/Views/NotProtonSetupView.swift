import AppKit
import SwiftUI
import ThresholdCore

struct NotProtonSetupView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var showRequirements = false
    @State private var showComposer = false
    @State private var isConfigured = false
    @State private var isInstalled = false
    @State private var isInstalling = false
    @State private var message: String?
    @State private var failed = false
    private let context: DiscoveryContext
    private let installer: NotProtonPluginInstaller

    init(context: DiscoveryContext) {
        self.context = context
        installer = NotProtonPluginInstaller(context: context)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Windows Games in Steam").font(.title2.weight(.semibold))
            Text("NotProton with the Threshold XR plugin is the preferred setup for running Windows VR games from macOS Steam.")
                .foregroundStyle(.secondary)

            GroupBox("NotProton and CrossOver") {
                VStack(alignment: .leading, spacing: 8) {
                    Text(isConfigured ? "NotProton and a Rosetta tool are configured." :
                        "Install NotProton yourself, then use it to set up Steam and a CrossOver Rosetta runner.")
                    HStack {
                        Link("Open NotProton Releases", destination: URL(string: "https://github.com/NotProtonNot/NotProton/releases")!)
                        Spacer()
                        Button("Requirements…") { showRequirements = true }
                        Button("Check Setup", action: refresh)
                    }
                }
                .padding(6)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            GroupBox("Threshold XR Plugin") {
                VStack(alignment: .leading, spacing: 8) {
                    if isInstalled {
                        Label("Plugin descriptors installed", systemImage: "checkmark.circle")
                    }
                    Text("Build a plugin from installed component versions, or import a prepared composition.")
                    HStack {
                        Button("Compose Plugin…") { showComposer = true }
                            .disabled(isInstalling)
                        Spacer()
                        if isInstalling { ProgressView().controlSize(.small) }
                        Button("Import Composition…", action: chooseComposition)
                            .disabled(!isConfigured || isInstalling)
                    }
                    if let message {
                        Text(message).font(.callout).foregroundStyle(failed ? .red : .secondary)
                            .textSelection(.enabled)
                    }
                }
                .padding(6)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            Text("Restart Steam after installing. In the game’s Compatibility settings, select the matching NotProton tool, then enable OpenXR (Threshold XR) under Developer. Choose the runner variants required by your composition and start Monado before launching.")
                .font(.callout).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
                    .disabled(isInstalling)
            }
        }
        .padding(20)
        .frame(width: 590)
        .fixedSize(horizontal: false, vertical: true)
        .interactiveDismissDisabled(isInstalling)
        .task { refresh() }
        .sheet(isPresented: $showRequirements, onDismiss: refresh) { WindowsRequirementsView(context: context) }
        .sheet(isPresented: $showComposer, onDismiss: refresh) { NotProtonCompositionView(context: context) }
    }

    private func refresh() {
        isConfigured = installer.isNotProtonConfigured
        isInstalled = installer.isPluginInstalled
    }

    private func chooseComposition() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.message = "Choose the prepared folder containing threshold-notproton.json."
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        isInstalling = true
        message = nil
        Task {
            do {
                let tools = try await Task.detached { [installer] in
                    try installer.install(from: folder)
                }.value
                failed = false
                message = "Installed for \(tools.joined(separator: ", "))."
            } catch {
                failed = true
                message = error.localizedDescription
            }
            isInstalling = false
            refresh()
        }
    }
}
