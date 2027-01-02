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
            settings("Display")
            if headset.has(.passthrough) { settings("Passthrough") }
            if headset.has(.playArea) { HeadsetPlayAreaSection() }
            settings("Floor & Recentring")
            if headset.has(.trackedControllers) { HeadsetControllersSection() }
            if headset.has(.eyeTracking) { HeadsetEyeSetupSection() }
            HeadsetAudioSection()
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
                    Text(status.headsetState == .notDetected ? "\(headset.connection)." : summary.1)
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
    private func settings(_ group: String) -> some View {
        if !model.settings(page: .headset, group: group).isEmpty || !model.settingSwitches(page: .headset, group: group).isEmpty {
            Section(group) { MonadoSettingRows(page: .headset, group: group) }
        }
    }
}
