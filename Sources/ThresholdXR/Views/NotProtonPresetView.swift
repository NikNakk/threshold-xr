import SwiftUI
import ThresholdCore

struct NotProtonPresetView: View {
    @Environment(\.dismiss) private var dismiss
    let title: String
    let appID: UInt32
    let settings: NotProtonGameSettings

    @State private var enabled = false
    @State private var preset = NotProtonGameSettings.Preset()
    @State private var features: NotProtonGameSettings.Capabilities?
    @State private var message: String?
    @State private var failed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.title2.bold())
            if let features {
                Form {
                    Section("Windows XR preset") {
                        Toggle("Use Threshold XR for this game", isOn: $enabled)
                        if enabled {
                            Picker("Graphics", selection: $preset.graphics) {
                                ForEach(NotProtonGameSettings.Graphics.allCases) { graphics in
                                    Text(graphics.title).tag(graphics)
                                        .disabled(graphics == .vulkan && !features.vulkan || graphics == .zink && !features.zink)
                                }
                            }
                            if !MacGraphics.runsKosmicKrisp {
                                Text("Vulkan and OpenGL games need macOS 26 or later.").font(.caption).foregroundStyle(.secondary)
                            }
                            Toggle("OpenVR through xrizer", isOn: $preset.openVR).disabled(!features.windowsOpenVR)
                            Picker("Foveation", selection: $preset.foveation) {
                                ForEach(NotProtonGameSettings.Foveation.allCases) { Text($0.title).tag($0) }
                            }
                            .disabled(!features.foveation)
                            if preset.foveation != .off { Toggle("Fixed foveation centre", isOn: $preset.fixedCentre) }
                            Picker("ASW", selection: $preset.asw) {
                                ForEach(NotProtonGameSettings.ASW.allCases) { Text($0.title).tag($0) }
                            }
                            Toggle("Auto-depth capture (ASW 2.0)", isOn: $preset.autoDepth)
                        }
                    }
                    .disabled(!features.gameSettings)
                    Section("Installed NotProton support") {
                        status("Per-game settings", features.gameSettings)
                        status("Plugin-selected variants", features.pluginVariants)
                        status("Windows OpenVR override", features.windowsOpenVR)
                        status("Plugin companions", features.companions)
                    }
                }
                .formStyle(.grouped)
            }
            if let message { Text(message).font(.callout).foregroundStyle(failed ? .red : .secondary).textSelection(.enabled) }
            HStack {
                Spacer()
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save", action: save).keyboardShortcut(.defaultAction)
                    .disabled(features?.gameSettings != true || (enabled && features?.openXR != true))
            }
        }
        .padding(20)
        .frame(width: 520, height: 520)
        .task {
            let settings = settings, id = appID
            features = await Task.detached { settings.capabilities }.value
            do { if let value = try settings.read(appID: id) { preset = value; enabled = true } }
            catch { message = error.localizedDescription; failed = true }
            if features?.gameSettings == false && message == nil {
                message = "Install a NotProton build with per-game settings support to use presets."
            }
        }
    }

    private func status(_ title: String, _ present: Bool) -> some View {
        LabeledContent(title, value: present ? "Available" : "Unavailable")
    }

    private func save() {
        do { try settings.save(enabled ? preset : nil, appID: appID); dismiss() }
        catch { message = error.localizedDescription; failed = true }
    }
}
