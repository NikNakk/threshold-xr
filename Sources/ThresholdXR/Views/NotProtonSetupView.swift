import AppKit
import SwiftUI
import ThresholdCore

struct NotProtonSetupView: View {
    @Environment(AppModel.self) private var model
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

    private var busy: Bool { isInstalling || model.isSwitchingStack }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Windows Games in Steam").font(.title2.weight(.semibold))
            Text("NotProton with the Threshold XR plugin lets you run Windows VR games from macOS Steam on unmodified CrossOver.")
                .foregroundStyle(.secondary)

            GroupBox("1. NotProton and CrossOver") {
                VStack(alignment: .leading, spacing: 8) {
                    Label(
                        isConfigured ? "NotProton and a CrossOver runner are configured." :
                            "Install CrossOver and NotProton, then set up a Rosetta runner in NotProton.",
                        systemImage: isConfigured ? "checkmark.circle.fill" : "exclamationmark.circle.fill"
                    )
                    .foregroundStyle(isConfigured ? .green : .orange)
                    HStack {
                        Link("Get NotProton", destination: URL(string: "https://github.com/NotProtonNot/NotProton/releases")!)
                        Spacer()
                        Button("Requirements…") { showRequirements = true }
                        Button("Check Again", action: refresh)
                    }
                }
                .padding(6)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            GroupBox("2. Threshold XR Plugin") {
                VStack(alignment: .leading, spacing: 8) {
                    if isInstalled {
                        Label("Plugin installed", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                    }
                    Text("Installs the Direct3D 11, Vulkan, and OpenGL VR components from your active stack into NotProton.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    HStack {
                        if !model.installedReleaseStacks.isEmpty {
                            Button(isInstalled ? "Update Plugin" : "Install Plugin") {
                                Task {
                                    await model.installWindowsPluginForActiveStack()
                                    refresh()
                                }
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(!isConfigured || busy)
                        }
                        Button("Customize…") { showComposer = true }
                            .disabled(busy)
                        Spacer()
                        if busy { ProgressView().controlSize(.small) }
                        if model.showDeveloperOptions {
                            Button("Import Composition…", action: chooseComposition)
                                .disabled(!isConfigured || busy)
                        }
                    }
                    if let result = model.lastWindowsPluginMessage ?? message {
                        Text(result).font(.callout).foregroundStyle(failed ? .red : .secondary)
                            .textSelection(.enabled)
                    }
                }
                .padding(6)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            GroupBox("3. Enable VR for a Game in Steam") {
                VStack(alignment: .leading, spacing: 4) {
                    Text("1. Restart Steam after installing the plugin for the first time. Updates need no restart; the next Windows game launch uses them.")
                    Text("2. Right-click a game → Properties → Compatibility, and select your NotProton tool.")
                    Text("3. Under Developer, turn on OpenXR (Threshold XR). Monado starts automatically when you press Play.")
                }
                .font(.callout)
                .foregroundStyle(.secondary)
                .padding(6)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            HStack {
                Spacer()
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
                    .disabled(busy)
            }
        }
        .padding(20)
        .frame(width: 590)
        .fixedSize(horizontal: false, vertical: true)
        .interactiveDismissDisabled(busy)
        .task {
            await model.refreshReleaseStacks()
            refresh()
        }
        .sheet(isPresented: $showRequirements, onDismiss: refresh) { WindowsRequirementsView(context: context) }
        .sheet(isPresented: $showComposer, onDismiss: refresh) { NotProtonCompositionView(context: context).environment(model) }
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
