import SwiftUI
import ThresholdCore

/// The app itself, updates, and options for the VR service. Everything about using the headset is on the Headset page.
struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @State private var servicePreset: MonadoServicePresets.Preset = .headset
    @State private var simulation = MonadoServicePresets.Simulation()
    @State private var confirmPreset = false

    var body: some View {
        Form {
            MonadoSettingsNotice()
            updatesSection
            appSection
            serviceSections
        }
        .formStyle(.grouped)
        .modifier(MonadoSettingsSaving())
        .onAppear { servicePreset = (try? MonadoServicePresets(context: model.context).current()) ?? .headset }
        .confirmationDialog("Apply the \(servicePreset.title) preset?", isPresented: $confirmPreset) {
            Button("Apply Preset", role: .destructive) {
                Task { await model.applyMonadoPreset(servicePreset, simulation: simulation) }
            }
        } message: {
            Text("Applying a preset reloads the service. Any running XR sessions will be interrupted.")
        }
    }

    // MARK: Threshold XR

    private var updatesSection: some View {
        Section {
            Toggle(isOn: Binding(get: { model.followExperimentalStacks }, set: { model.followExperimentalStacks = $0 })) {
                Text("Offer experimental updates")
                Text("Newer VR components that pass our automatic checks but may not have been tried in a headset.")
            }
        } header: {
            Text("Updates")
        } footer: {
            Text("Home shows a newer set of VR components when there is one.").foregroundStyle(.secondary)
        }
    }

    private var appSection: some View {
        Section {
            ForEach(SettingsCatalog.app.filter { model.showDeveloperOptions || !$0.isDeveloper }) { descriptor in
                AppSettingRow(descriptor: descriptor)
            }
            Toggle(isOn: Binding(get: { model.showDeveloperOptions }, set: { model.showDeveloperOptions = $0 })) {
                Text("Show developer options")
                Text("Local builds, build snapshots, component tools and games we are still testing.")
            }
        } header: {
            Text("Threshold XR")
        } footer: {
            Text("These change as soon as you set them.").foregroundStyle(.secondary)
        }
    }

    // MARK: VR service

    @ViewBuilder
    private var serviceSections: some View {
        ForEach(model.settingGroups(page: .settings), id: \.self) { group in
            Section(group) { MonadoSettingRows(page: .settings, group: group) }
        }
        if model.showDeveloperOptions {
            Section("Service preset") {
                Picker("Preset", selection: $servicePreset) {
                    ForEach(MonadoServicePresets.Preset.allCases) { Text($0.title).tag($0) }
                }
                if servicePreset == .simulator {
                    Toggle("Rotate view", isOn: $simulation.rotate)
                    TextField("Pitch (degrees)", value: $simulation.pitch, format: .number)
                    TextField("Yaw (degrees)", value: $simulation.yaw, format: .number)
                    TextField("Width (pixels)", value: $simulation.width, format: .number)
                    TextField("Height (pixels)", value: $simulation.height, format: .number)
                }
                Button("Apply Preset…") { confirmPreset = true }
                    .disabled(model.busyAction != nil || !model.monadoSettingDrafts.isEmpty || model.monado?.installation.isInstalled != true)
            }
            Section {
                if let agent = model.monado?.installation.agentPlistURL {
                    LabeledContent("Stored in") { PathText(path: agent.path) }
                }
                if let backup = model.lastBackup {
                    Button("Show Last Backup") { model.reveal(backup.path) }.buttonStyle(.link)
                }
            } header: {
                Text("Service settings file")
            } footer: {
                Text("The Headset page's settings are here too. Threshold XR changes only the variables you edit and backs up the file first.")
                    .foregroundStyle(.secondary)
            }
        }
    }
}

private struct AppSettingRow: View {
    @Environment(AppModel.self) private var model
    let descriptor: SettingDescriptor
    @State private var current: SettingValue?

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                Text(descriptor.title)
                Text(descriptor.detail).font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 16)
            SettingControl(descriptor: descriptor, value: current) { newValue in
                do {
                    try model.preferences.set(newValue, for: descriptor)
                    current = newValue
                    model.preferencesChanged()
                } catch {
                    model.error = UserFacingError("Could not change \(descriptor.title)", error)
                }
            }
            .frame(maxWidth: 320, alignment: .trailing)
        }
        .onAppear { current = model.preferences.effectiveValue(for: descriptor) }
    }
}
