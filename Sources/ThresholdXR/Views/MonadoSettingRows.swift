import SwiftUI
import ThresholdCore

/// A staged edit to a Monado setting.
enum DraftChange: Equatable {
    case set(SettingValue)
    case reset
}

/// Monado's settings in one group, for a section of the Headset or Settings page. Shows only what
/// the headset has, and the advanced and developer ones only when asked for.
struct MonadoSettingRows: View {
    @Environment(AppModel.self) private var model
    let page: SettingPage
    let group: String

    var body: some View {
        ForEach(model.settingSwitches(page: page, group: group)) { item in
            SettingSwitchRow(item: item)
        }
        ForEach(model.settings(page: page, group: group), id: \.descriptor.id) { value in
            MonadoSettingRow(value: value, draft: Binding(
                get: { model.monadoSettingDrafts[value.descriptor.id] },
                set: { model.monadoSettingDrafts[value.descriptor.id] = $0 }))
        }
    }
}

/// Several settings that only work together, as one switch.
private struct SettingSwitchRow: View {
    @Environment(AppModel.self) private var model
    let item: SettingSwitch

    var body: some View {
        let state = item.state(model.shownSetting)
        let supported = model.supports(item)
        VStack(alignment: .leading, spacing: 6) {
            Toggle(isOn: Binding(get: { state == .on }, set: { model.stage(item, on: $0) })) {
                HStack(spacing: 6) {
                    Text(item.title)
                    if item.on.keys.contains(where: { model.monadoSettingDrafts[$0] != nil }) {
                        StatusPill(text: "Edited", tone: .neutral)
                    }
                }
                Text(item.detail).fixedSize(horizontal: false, vertical: true)
            }
            .toggleStyle(.switch)
            .disabled(!supported)
            if !supported {
                UnsupportedSettingNote()
            } else if state == .partly {
                Label("Only partly turned on. Turn it on here to finish.", systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(.orange)
            }
        }
        .padding(.vertical, 2)
    }
}

private struct UnsupportedSettingNote: View {
    var body: some View {
        Label("The VR components on this Mac don't have this setting.", systemImage: "info.circle")
            .font(.caption).foregroundStyle(.secondary)
    }
}

private struct MonadoSettingRow: View {
    @Environment(AppModel.self) private var model
    let value: MonadoSettingValue
    @Binding var draft: DraftChange?

    private var descriptor: SettingDescriptor { value.descriptor }

    var body: some View {
        let supported = value.recognisedByInstalledService != false
        let blocked = model.blockedReason(for: descriptor.id)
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
                SettingControl(descriptor: descriptor, value: model.shownSetting(descriptor.id)) { draft = .set($0) }
                    .frame(maxWidth: 320, alignment: .trailing)
                    .disabled(!supported || blocked != nil)
            }
            if model.showDeveloperOptions || canReset {
                HStack(spacing: 10) {
                    if model.showDeveloperOptions {
                        Text(descriptor.environmentVariable ?? "").font(.caption.monospaced())
                        Text(stateText).font(.caption)
                    }
                    Spacer()
                    if canReset {
                        Button("Reset to Default") { draft = value.isSet ? .reset : nil }
                            .buttonStyle(.link)
                            .font(.caption)
                            .disabled(draft == .reset)
                            .help("Use Monado's own value\(descriptor.defaultValue.map { " (\(display($0)))" } ?? "").")
                    }
                }
                .foregroundStyle(.secondary)
            }
            if !supported {
                UnsupportedSettingNote()
            } else if let blocked {
                Label(blocked, systemImage: "info.circle").font(.caption).foregroundStyle(.secondary)
            }
            if value.isPendingReload && draft == nil {
                Label(descriptor.id == "monado.brightness" && model.brightnessShownNow && model.monado?.isServiceRunning == true
                    ? "In use now. Reload the VR service after this game to keep it." : "Saved, but not in use yet.", systemImage: "arrow.triangle.2.circlepath")
                    .font(.caption).foregroundStyle(.orange)
            }
        }
        .padding(.vertical, 2)
    }

    /// Resetting a saved value that already equals the default would change nothing the user can see.
    private var canReset: Bool {
        draft != nil || (value.isSet && (value.value != descriptor.defaultValue || model.showDeveloperOptions))
    }

    private func display(_ value: SettingValue) -> String {
        switch descriptor.type {
        case let .choice(choices): choices.first { $0.value == value }?.title ?? value.displayString
        case .fraction: (value.decimal ?? 0).formatted(.percent.precision(.fractionLength(0)))
        case let .integer(_, unit), let .decimal(_, _, unit): [value.displayString, unit].compactMap { $0 }.joined(separator: " ")
        default: value.displayString
        }
    }

    private var stateText: String {
        if draft == .reset { return "Will use default" }
        if let raw = value.raw { return value.value == nil ? "Saved: \(raw) (unrecognised)" : "Saved: \(raw)" }
        return "Not set"
    }
}

/// Saving and reloading Monado's settings, the same on every page that edits them.
struct MonadoSettingsSaving: ViewModifier {
    @Environment(AppModel.self) private var model
    @State private var saving = false

    func body(content: Content) -> some View {
        content
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if !model.monadoSettingDrafts.isEmpty { bar }
            }
            .toolbar {
                ToolbarItem {
                    Toggle("Show Advanced", isOn: Binding(
                        get: { model.showAdvancedSettings }, set: { model.showAdvancedSettings = $0 }))
                        .toggleStyle(.switch)
                        .help("Show settings most people don't need")
                }
            }
    }

    private var bar: some View {
        let count = model.draftCount
        let autoReload = model.monado?.isServiceRunning == false
        return VStack(spacing: 0) {
            Divider()
            HStack(spacing: 12) {
                if let problem = model.monadoDraftValidationProblem {
                    Label(problem, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                        .font(.callout)
                } else {
                    Label("\(count) unsaved \(count == 1 ? "change" : "changes")", systemImage: "circle.fill")
                        .font(.callout.weight(.medium))
                }
                Spacer()
                Button("Revert") { model.monadoSettingDrafts.removeAll() }
                    .disabled(saving)
                Button(autoReload ? "Save & Apply" : "Save Changes") {
                    saving = true
                    Task {
                        _ = await model.saveMonadoSettingDrafts(autoReload: autoReload)
                        saving = false
                    }
                }
                .keyboardShortcut("s", modifiers: .command)
                .buttonStyle(.borderedProminent)
                .disabled(saving || model.monadoDraftValidationProblem != nil)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
            .background(.bar)
        }
    }
}

/// Says when saved settings are waiting for the VR service to reload, and why settings are missing.
struct MonadoSettingsNotice: View {
    @Environment(AppModel.self) private var model
    @State private var confirmReload = false

    var body: some View {
        if model.monadoSettingsError != nil, model.monado?.installation.isInstalled == false {
            Section {
                HStack {
                    Label("Install the VR components to change these settings.", systemImage: "info.circle")
                    Spacer()
                    Button("Set Up…") { model.showSetupAssistant = true }
                }
            }
        } else if let error = model.monadoSettingsError {
            Section { Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange) }
        } else if let status = model.monado, !status.pendingEnvironmentChanges.isEmpty {
            Section {
                HStack(alignment: .top) {
                    Image(systemName: "exclamationmark.arrow.triangle.2.circlepath").foregroundStyle(.orange)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Saved changes are not in use yet").font(.headline)
                        Text("They start working when the VR service reloads."
                            + (model.showDeveloperOptions ? " Waiting: \(status.pendingEnvironmentChanges.joined(separator: ", "))." : ""))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer()
                    Button("Reload Service…") { confirmReload = true }
                        .disabled(model.busyAction != nil)
                }
                .padding(.vertical, 4)
            }
            .confirmationDialog("Reload the VR service?", isPresented: $confirmReload) {
                Button("Reload Service", role: .destructive) { model.perform(.reload) }
            } message: {
                Text(status.isServiceRunning
                    ? "This ends VR in any game that is running. The service starts again when a game connects."
                    : "No game is using it. The service starts again when a game connects.")
            }
        }
    }
}

/// A native control for a setting type. Text and number fields commit on
/// Return or when focus leaves the field.
struct SettingControl: View {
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
        case let .fraction(range):
            HStack(spacing: 8) {
                Slider(value: Binding(get: { value?.decimal ?? range.upperBound },
                                      set: { onChange(.decimal(($0 * 100).rounded() / 100)) }), in: range)
                    .labelsHidden()
                    .frame(width: 180)
                    .accessibilityLabel(descriptor.title)
                Text((value?.decimal ?? range.upperBound).formatted(.percent.precision(.fractionLength(0))))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .frame(width: 42, alignment: .trailing)
            }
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
