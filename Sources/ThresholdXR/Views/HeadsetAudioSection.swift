import SwiftUI
import ThresholdCore

struct HeadsetAudioSection: View {
    @Environment(AppModel.self) private var model

    private var state: HeadsetAudioState { model.headsetAudioState }
    private var device: HeadsetAudioDevice? { state.selectedDevice }

    var body: some View {
        Section("Audio") {
            Picker("Headset output", selection: Binding(
                get: { state.pairedUID },
                set: { model.headsetAudio.selectOutput(uid: $0) }
            )) {
                Text("Detect the headset automatically").tag(String?.none)
                if let paired = state.pairedUID, device == nil {
                    Text("Paired output (disconnected)").tag(Optional(paired))
                }
                ForEach(state.devices) { output in
                    Text("\(output.name) · \(output.transport)\(disambiguation(for: output))").tag(Optional(output.uid))
                }
            }

            LabeledContent("Detected output", value: device?.name ?? "None")
            LabeledContent("macOS output", value: state.devices.first { $0.uid == state.defaultOutputUID }?.name ?? "Unavailable")

            Toggle("Route audio during VR sessions", isOn: Binding(
                get: { state.automaticRouting },
                set: { model.headsetAudio.setAutomaticRouting($0) }
            ))
            if state.automaticRouting && !model.preferences.automaticRuntimeQueries {
                HStack {
                    Text("Threshold XR needs to follow what the VR service is doing to know when a session starts.")
                        .font(.callout).foregroundStyle(.secondary)
                    Spacer()
                    Button("Turn On") { model.setAutomaticRuntimeQueries(true) }
                }
            }

            Toggle(isOn: Binding(
                get: { model.headsetMediaKeys.isEnabled },
                set: { model.headsetMediaKeys.setEnabled($0) }
            )) {
                Text("Use Mac volume keys for headset audio")
                Text("Applies to software volume and mute while Threshold XR manages the default output.")
            }
            if model.headsetMediaKeys.needsPermission {
                LabeledContent {
                    Button("Check Permission") { model.headsetMediaKeys.refreshPermission(prompt: true) }
                } label: {
                    Text("Keyboard permission required")
                    Text("Allow Threshold XR in Privacy & Security under Device Control and Data Access (Accessibility on earlier macOS).")
                }
            }

            HStack {
                Text(state.routingStatus).foregroundStyle(.secondary)
                Spacer()
                if state.managingOutput || state.wantsOutput {
                    Button("Release Headset Output") { model.headsetAudio.restoreOutput() }
                } else {
                    Button("Use Headset Output") { model.headsetAudio.useHeadsetOutput() }
                        .disabled(device?.canBeDefault != true)
                }
            }

            if let device {
                let volumeAvailable = device.nativeVolume || device.softwareAvailable
                let muteAvailable = device.nativeMute || device.softwareAvailable
                LabeledContent {
                    Slider(value: Binding(
                        get: { Double(state.level.volume) },
                        set: { model.headsetAudio.setVolume(Float($0)) }
                    ), in: 0...1)
                    .accessibilityLabel("Headset volume")
                    .frame(maxWidth: 240)
                    Text(state.level.volume.formatted(.percent.precision(.fractionLength(0))))
                        .monospacedDigit().frame(minWidth: 44, alignment: .trailing)
                } label: {
                    Text("Volume")
                    Text(controlLabel(native: device.nativeVolume, software: device.softwareAvailable))
                }
                .disabled(!volumeAvailable)

                Toggle(isOn: Binding(
                    get: { state.level.muted },
                    set: { model.headsetAudio.setMuted($0) }
                )) {
                    Text("Mute")
                    Text(controlLabel(native: device.nativeMute, software: device.softwareAvailable))
                }
                .disabled(!muteAvailable)
            }

            if let error = state.error {
                Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            }
            if state.tapStatus != .idle, state.wantsOutput {
                Button("Retry Software Audio") { model.headsetAudio.retryProcessing() }
            }
        }
    }

    private func disambiguation(for output: HeadsetAudioDevice) -> String {
        let matches = state.devices.filter { $0.name == output.name && $0.transport == output.transport }
        return matches.count > 1 ? " · \(output.uid)" : ""
    }

    private func controlLabel(native: Bool, software: Bool) -> String {
        if native { return "Hardware" }
        return software ? "Software" : "Unavailable"
    }
}
