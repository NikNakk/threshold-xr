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
