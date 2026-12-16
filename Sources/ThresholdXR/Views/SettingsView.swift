import SwiftUI
import ThresholdCore

/// A staged edit to a Monado setting.
enum DraftChange: Equatable {
    case set(SettingValue)
    case reset
}

struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @State private var showAdvanced = false
    @State private var confirmReload = false
    @State private var saving = false
    @State private var servicePreset: MonadoServicePresets.Preset = .headset
    @State private var simulation = MonadoServicePresets.Simulation()
    @State private var confirmPreset = false

    var body: some View {
        Form {
            presetSection
            monadoSection
            appSection
            stackSection
        }
        .formStyle(.grouped)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if !model.monadoSettingDrafts.isEmpty {
                unsavedChangesBar
            }
        }
        .toolbar {
            ToolbarItem {
                Toggle("Show Advanced", isOn: $showAdvanced)
                    .toggleStyle(.switch)
                    .help("Show advanced and developer settings")
            }
        }
        .onAppear {
            showAdvanced = model.preferences.showAdvancedSettings
            servicePreset = (try? MonadoServicePresets(context: model.context).current()) ?? .headset
        }
        .confirmationDialog("Apply the \(servicePreset.title) preset?", isPresented: $confirmPreset) {
            Button("Apply Preset", role: .destructive) {
                Task { await model.applyMonadoPreset(servicePreset, simulation: simulation) }
            }
        } message: {
            Text("Applying a preset reloads the service. Any running XR sessions will be interrupted.")
        }
        .onChange(of: showAdvanced) { _, value in model.preferences.showAdvancedSettings = value }
        .confirmationDialog("Reload Monado's LaunchAgent?", isPresented: $confirmReload) {
            Button("Reload Service", role: .destructive) { model.perform(.reload) }
        } message: {
            Text(reloadMessage)
        }
    }

    private var showsDeveloperPresets: Bool { showAdvanced || model.showDeveloperOptions }

    @ViewBuilder
    private var presetSection: some View {
        if showsDeveloperPresets {
            Section("Monado Service Preset") {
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
        }
    }

    // MARK: Monado

    @ViewBuilder
    private var monadoSection: some View {
        let values = model.monadoSettings.filter { showAdvanced || !$0.descriptor.isAdvanced }
        let groups = Dictionary(grouping: values, by: \.descriptor.group)
        let order = SettingsCatalog.monado.map(\.group).reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }

        Section {
            if let error = model.monadoSettingsError {
                Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            } else {
                if showsDeveloperPresets {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("These values are stored in Monado's own LaunchAgent, where Monado's installer and preference scripts keep them. Threshold XR edits only the variables you change and backs up the file first.")
                            .foregroundStyle(.secondary)
                        if let agent = model.monado?.installation.agentPlistURL {
                            PathText(path: agent.path)
                        }
                        if let backup = model.lastBackup {
                            Button("Show Last Backup") { model.reveal(backup.path) }
                                .buttonStyle(.link)
                        }
                    }
                }
                pendingBanner
            }
        } header: {
            Text("Monado").font(.title3.weight(.semibold))
        }

        ForEach(order.filter { groups[$0] != nil }, id: \.self) { group in
            Section(group) {
                ForEach(groups[group] ?? [], id: \.descriptor.id) { value in
                    MonadoSettingRow(value: value, draft: binding(for: value.descriptor.id), showTechnical: showsDeveloperPresets)
                }
            }
        }
    }

    private var unsavedChangesBar: some View {
        let count = model.monadoSettingDrafts.count
        let autoReload = model.monado?.isServiceRunning == false
        return VStack(spacing: 0) {
            Divider()
            HStack(spacing: 12) {
                if let problem = model.monadoDraftValidationProblem {
                    Label(problem, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                        .font(.callout)
                } else {
                    Label(
                        "\(count) unsaved Monado \(count == 1 ? "change" : "changes")",
                        systemImage: "circle.fill"
                    )
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.primary)
                }
                Spacer()
                Button("Revert") { model.monadoSettingDrafts.removeAll() }
                    .disabled(saving)
                Button(autoReload ? "Save & Apply" : "Save Changes") { save(autoReload: autoReload) }
                    .keyboardShortcut("s", modifiers: .command)
                    .buttonStyle(.borderedProminent)
                    .disabled(saving || model.monadoDraftValidationProblem != nil)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
            .background(.bar)
        }
    }

    @ViewBuilder
    private var pendingBanner: some View {
        if let status = model.monado, !status.pendingEnvironmentChanges.isEmpty {
            HStack(alignment: .top) {
                Image(systemName: "exclamationmark.arrow.triangle.2.circlepath").foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Saved changes are not active yet").font(.headline)
                    Text("launchd reads the LaunchAgent only when it is loaded. Reload it to apply: \(status.pendingEnvironmentChanges.joined(separator: ", ")).")
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                Button("Reload Service…") { confirmReload = true }
                    .disabled(model.busyAction != nil)
            }
            .padding(.vertical, 4)
        }
    }

    private var reloadMessage: String {
        guard let status = model.monado else { return "" }
        if status.isServiceRunning {
            let clients = status.connectedClientEstimate ?? 0
            return "Monado is running\(clients > 0 ? " with \(clients) connection(s)" : ""). Reloading stops it; applications will start it again with the new settings when they connect."
        }
        return "Monado is idle. Reloading re-registers it with the new settings; it will start on demand as before."
    }

    private func binding(for id: String) -> Binding<DraftChange?> {
        Binding(get: { model.monadoSettingDrafts[id] }, set: { model.monadoSettingDrafts[id] = $0 })
    }

    private func save(autoReload: Bool = false) {
        saving = true
        Task {
            _ = await model.saveMonadoSettingDrafts(autoReload: autoReload)
            saving = false
        }
    }

    // MARK: Threshold XR

    @ViewBuilder
    private var stackSection: some View {
        Section {
            Toggle("Recommend experimental stacks", isOn: Binding(
                get: { model.followExperimentalStacks }, set: { model.followExperimentalStacks = $0 }))
            Toggle("Show developer options", isOn: Binding(
                get: { model.showDeveloperOptions }, set: { model.showDeveloperOptions = $0 }))
        } header: {
            Text("Stacks").font(.title3.weight(.semibold))
        } footer: {
            Text("Experimental stacks pass automated checks but have no headset sign-off. Developer options expose Local Build Overrides, build snapshots, and component tools in Components.")
                .foregroundStyle(.secondary)
        }
    }

    private var appSection: some View {
        Section {
            ForEach(SettingsCatalog.app) { descriptor in
                AppSettingRow(descriptor: descriptor)
            }
        } header: {
            Text("Threshold XR").font(.title3.weight(.semibold))
        } footer: {
            Text("Stored in Threshold XR's preferences. Changes apply immediately.")
                .foregroundStyle(.secondary)
        }
    }
}

// MARK: Rows

private struct MonadoSettingRow: View {
    @Environment(AppModel.self) private var model
    let value: MonadoSettingValue
    @Binding var draft: DraftChange?
    var showTechnical: Bool = false

    private var descriptor: SettingDescriptor { value.descriptor }

    /// The value shown in the control: draft, else saved, else default.
    private var shown: SettingValue? {
        switch draft {
        case let .set(v): return v
        case .reset: return descriptor.defaultValue
        case nil: return value.effectiveValue
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(descriptor.title)
                        if draft != nil { StatusPill(text: "Edited", tone: .neutral) }
                        if descriptor.isDeveloper { StatusPill(text: "Developer", tone: .inactive) }
                    }
                    Text(descriptor.detail).font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 16)
                SettingControl(descriptor: descriptor, value: shown) { draft = .set($0) }
                    .frame(maxWidth: 320, alignment: .trailing)
            }
            HStack(spacing: 10) {
                if showTechnical {
                    Text(descriptor.environmentVariable ?? "").font(.caption.monospaced())
                }
                Text(stateText).font(.caption)
                if showTechnical {
                    Text(descriptor.applyMode.rawValue).font(.caption)
                }
                Spacer()
                if value.isSet || draft == .set(descriptor.defaultValue ?? .text("")) {
                    Button("Reset to Default") { draft = .reset }
                        .buttonStyle(.link)
                        .font(.caption)
                        .disabled(draft == .reset)
                        .help("Remove the custom setting so Monado uses its built-in default.")
                }
            }
            .foregroundStyle(.secondary)
            if value.recognisedByInstalledService == false {
                Label("The installed monado-service does not read this variable.", systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(.orange)
            }
            if value.isPendingReload && draft == nil {
                Label("Saved value differs from the running configuration (\(value.loadedRaw ?? "unset")).", systemImage: "arrow.triangle.2.circlepath")
                    .font(.caption).foregroundStyle(.orange)
            }
        }
        .padding(.vertical, 2)
    }

    private var stateText: String {
        if draft == .reset { return "Will use default" }
        if let raw = value.raw {
            return value.value == nil ? "Saved: \(raw) (unrecognised)" : "Saved"
        }
        let defaultText = descriptor.defaultValue.map { " (\($0.displayString))" } ?? ""
        return "Not set · Monado default\(defaultText)"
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

/// A native control for a setting type. Text and number fields commit on
/// Return or when focus leaves the field.
private struct SettingControl: View {
    let descriptor: SettingDescriptor
    let value: SettingValue?
    let onChange: (SettingValue) -> Void
    @State private var text = ""
    @FocusState private var focused: Bool

    var body: some View {
        switch descriptor.type {
        case .toggle:
            Toggle("", isOn: Binding(get: { value?.bool ?? false }, set: { onChange(.bool($0)) }))
                .labelsHidden()
                .toggleStyle(.switch)
        case let .choice(choices):
            Picker("", selection: Binding(get: { value ?? choices.first?.value ?? .integer(0) }, set: { onChange($0) })) {
                ForEach(choices, id: \.value) { choice in Text(choice.title).tag(choice.value) }
            }
            .labelsHidden()
            .fixedSize()
        case let .integer(_, unit), let .decimal(_, _, unit):
            HStack(spacing: 4) {
                TextField("", text: $text)
                    .textFieldStyle(.roundedBorder)
                    .multilineTextAlignment(.trailing)
                    .frame(width: 90)
                    .focused($focused)
                    .onSubmit(commitNumber)
                    .onChange(of: focused) { _, isFocused in if !isFocused { commitNumber() } }
                if let unit { Text(unit).foregroundStyle(.secondary) }
            }
            .onAppear { text = value?.displayString ?? "" }
            .onChange(of: value) { _, newValue in if !focused { text = newValue?.displayString ?? "" } }
        case .filePath, .directoryPath, .text:
            HStack(spacing: 4) {
                TextField("", text: $text)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.callout, design: .monospaced))
                    .focused($focused)
                    .onSubmit { commitText() }
                    .onChange(of: focused) { _, isFocused in if !isFocused { commitText() } }
                if descriptor.type != .text {
                    Button("Choose…", action: choose)
                }
            }
            .onAppear { text = value?.text ?? "" }
            .onChange(of: value) { _, newValue in if !focused { text = newValue?.text ?? "" } }
        }
    }

    private func commitNumber() {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        let parsed: SettingValue?
        if case .integer = descriptor.type { parsed = Int(trimmed).map(SettingValue.integer) }
        else { parsed = Double(trimmed).map(SettingValue.decimal) }
        if let parsed, parsed != value { onChange(parsed) }
        else if parsed == nil { text = value?.displayString ?? "" }
    }

    private func commitText() {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        if !trimmed.isEmpty, trimmed != value?.text { onChange(.text(trimmed)) }
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = descriptor.type == .directoryPath
        panel.canChooseFiles = descriptor.type != .directoryPath
        if case let .filePath(extensions) = descriptor.type, !extensions.isEmpty {
            panel.allowedContentTypes = extensions.compactMap { .init(filenameExtension: $0) }
        }
        if panel.runModal() == .OK, let url = panel.url {
            text = url.path
            onChange(.text(url.path))
        }
    }
}
