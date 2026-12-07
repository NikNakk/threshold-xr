import SwiftUI
import ThresholdCore

/// A Mac game's settings: the same file its headset menu saves.
struct NativeGameSettingsView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let game: NativeGame

    @State private var settings: NativeGameSettings?
    @State private var profile = NativeGameProfile()
    @State private var resolution = ""
    @State private var message: String?

    private var isRunning: Bool {
        model.launches.activeRecord(for: "native.\(game.id)") != nil || ProcessTable.isRunning(named: game.definition.executable)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(game.definition.name).font(.title2.bold())
            Text("These are the settings in the game's headset menu. Changes apply the next time it starts.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if let settings {
                Form {
                    Section {
                        Picker("Resolution", selection: $resolution) {
                            Text("Automatic (\(automaticResolution.text))").tag("")
                            ForEach(resolutions, id: \.self) { Text($0).tag($0) }
                        }
                    } header: { Text("Window") } footer: {
                        Text("Both eyes side by side. Higher is sharper and slower.")
                    }
                    ForEach(settings.sections, id: \.title) { section in
                        Section(section.title) {
                            ForEach(section.settings) { row($0) }
                        }
                    }
                }
                .formStyle(.grouped)
            }
            if isRunning {
                Label("\(game.definition.name) is running. Change its settings in the headset menu, or quit it first.", systemImage: "info.circle")
                    .font(.callout).foregroundStyle(.secondary)
            }
            if let message { Text(message).font(.callout).foregroundStyle(.red).textSelection(.enabled) }
            HStack {
                Button("Use Defaults") { useDefaults() }.disabled(settings == nil)
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") { save() }.keyboardShortcut(.defaultAction).disabled(settings == nil || isRunning)
            }
        }
        .padding(20)
        .frame(width: 520, height: 620)
        .task { load() }
    }

    private var automaticResolution: NativeGameResolution {
        game.savedResolution(context: model.context) ?? .standard
    }

    private var resolutions: [String] {
        var list = ["1280x720", "1600x900", "1920x1080", "2560x1440", "3200x1800", "3840x2160"]
        if !resolution.isEmpty, !list.contains(resolution) { list.append(resolution) }
        return list
    }

    @ViewBuilder
    private func row(_ setting: NativeGameSettings.Setting) -> some View {
        let value = profile.value(setting)
        if setting.kind == .toggle {
            Toggle(setting.label, isOn: Binding(get: { value == .bool(true) }, set: { profile.set(.bool($0), for: setting) }))
        } else {
            Picker(setting.label, selection: Binding(get: { profile.value(setting) }, set: { profile.set($0, for: setting) })) {
                if setting.kind == .console {
                    Text(setting.label(for: nil)).tag(NativeGameSettings.Value?.none)
                }
                ForEach(setting.choices, id: \.self) { Text($0.label).tag(Optional($0.value)) }
                // A value between the menu's steps, set by hand.
                if let value, !setting.choices.contains(where: { $0.value == value }) {
                    Text(setting.label(for: value)).tag(Optional(value))
                }
            }
        }
    }

    private func load() {
        do {
            settings = try NativeGameSettings.read(game.package.settings(of: game.id))
            profile = try NativeGameProfile.read(game.profileURL(context: model.context))
            resolution = profile.resolution?.text ?? ""
        } catch {
            settings = nil
            message = error.localizedDescription
        }
    }

    private func useDefaults() {
        for setting in settings?.settings ?? [] { profile.set(setting.initial, for: setting) }
        resolution = ""
    }

    private func save() {
        guard let settings else { return }
        profile.resolution = NativeGameResolution(resolution)
        do {
            try profile.write(to: game.profileURL(context: model.context), settings: settings)
            model.record(.info, "Saved settings for \(game.definition.name).")
            // Its launch arguments may have changed.
            Task { await model.discoverComponents() }
            dismiss()
        } catch { message = error.localizedDescription }
    }
}
