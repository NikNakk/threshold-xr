import SwiftUI
import ThresholdCore

/// Everything about using the headset. What it shows comes from the headset's ``HeadsetModel``.
struct HeadsetView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let headset = model.headsetModel
        Form {
            MonadoSettingsNotice()
            connection(headset)
            if headset.has(.wireless) {
                wiFi
                WirelessHeadsetsSection()
                settings("Wi-Fi Picture", title: "Picture")
            }
            settings("Display")
            if headset.has(.passthrough) { settings("Passthrough") }
            if headset.has(.playArea) { HeadsetPlayAreaSection() }
            settings("Floor & Recentring")
            if headset.has(.trackedControllers) { HeadsetControllersSection() }
            if headset.has(.eyeTracking) { HeadsetEyeSetupSection() }
            if !headset.has(.wireless) {
                HeadsetAudioSection()
                wiFi
            }
        }
        .formStyle(.grouped)
        .modifier(MonadoSettingsSaving())
        .alert(item: Bindable(model).headsetDisplayError) { error in
            Alert(title: Text(error.title), message: Text(error.message), dismissButton: .default(Text("OK")))
        }
    }

    @ViewBuilder
    private func connection(_ headset: HeadsetModel) -> some View {
        if let status = model.monado {
            let summary = status.headsetSummary
            Section {
                LabeledContent {
                    StatusPill(text: summary.0, tone: summary.2)
                } label: {
                    Text(headset.name)
                    Text([.notDetected, .lookingOverWiFi].contains(status.headsetState) ? "\(headset.connection)." : summary.1)
                }
                if headset.support == .experimental {
                    Label("We haven't tested this headset much. Some things may not work.", systemImage: "flask")
                        .font(.callout).foregroundStyle(.orange)
                }
                if let display = headset.display { displayRow(display, headset: headset) }
                if let limitation = headset.limitation {
                    Text(limitation).font(.callout).foregroundStyle(.secondary)
                }
            }
        }
    }

    /// Lets macOS show the display of a headset it hides.
    @ViewBuilder
    private func displayRow(_ display: HeadsetDisplayOverride, headset: HeadsetModel) -> some View {
        // Read again after a change.
        let _ = model.headsetDisplayRevision
        if display.isHidden() {
            LabeledContent {
                Button("Show Display…") { model.setHeadsetDisplay(display, name: headset.name, shown: true) }
            } label: {
                Text("Display")
                Text("macOS hides this headset's display, so games can't use it. Showing it needs an administrator's password. Afterwards, unplug the headset's DisplayPort cable and plug it back in.")
            }
        } else if display.isLifted(), model.showAdvancedSettings {
            LabeledContent {
                Button("Hide Display…") { model.setHeadsetDisplay(display, name: headset.name, shown: false) }
            } label: {
                Text("Display")
                Text("macOS shows this headset's display. If you stop using the headset, you can undo that.")
            }
        }
    }

    @ViewBuilder
    private var wiFi: some View {
        if model.offersWiFi { settings("Wi-Fi") }
    }

    @ViewBuilder
    private func settings(_ group: String, title: String? = nil) -> some View {
        if !model.settings(page: .headset, group: group).isEmpty || !model.settingSwitches(page: .headset, group: group).isEmpty {
            Section(title ?? group) { MonadoSettingRows(page: .headset, group: group) }
        }
    }
}

/// Which headsets may play over Wi-Fi, and allowing a new one.
private struct WirelessHeadsetsSection: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let allowed = model.wirelessHeadsets.entries
        let asking = model.askingWirelessHeadsets
        Section("Your Headsets") {
            ForEach(asking, id: \.self) { name in
                LabeledContent {
                    Button("Allow") { Task { await model.allowWirelessHeadset(name) } }
                        .buttonStyle(.borderedProminent)
                } label: {
                    Text(name)
                    Text("Wants to connect. Allow it if this is the name ALVR shows on your headset.")
                }
            }
            ForEach(allowed, id: \.self) { entry in
                LabeledContent(entry) {
                    Button("Remove") { Task { await model.removeWirelessHeadset(entry) } }
                }
            }
            if let status = model.monado, status.headsetState == .notDetected || status.headsetState == .lookingOverWiFi {
                LabeledContent {
                    if status.isServiceRunning {
                        ProgressView().controlSize(.small)
                    } else {
                        Button("Look for Headsets") { model.perform(.start) }
                    }
                } label: {
                    Text(status.isServiceRunning ? "Looking for headsets" : allowed.isEmpty ? "Add a headset" : "Add another headset")
                    Text("Open ALVR on a headset on the same network. It appears here the first time. If your Mac asks whether Monado may find devices on your network, allow it.")
                }
            }
        }
        .disabled(model.busyAction != nil)
    }
}
