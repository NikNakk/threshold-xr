import SwiftUI
import ThresholdCore

struct HeadsetEyeSetupSection: View {
    @Environment(AppModel.self) private var model
    @State private var lensFitReference: EyeSetupStatus?

    var body: some View {
        if let installation = model.monado?.installation {
            Section("Eyes & Lens Fit") {
                if let modified = model.eyeCalibrationModified {
                    LabeledContent("Eye calibration") {
                        Text(modified.formatted(date: .abbreviated, time: .shortened))
                            .foregroundStyle(.secondary)
                    }
                }

                if model.eyeSetupExecutable != nil {
                    controls(installation: installation)

                    if case .eyeSetup = model.activeCalibrationTask, let progress = model.eyeSetupStatus {
                        statusView(progress)
                    }
                } else {
                    Text("Eye setup requires a Monado build with the PS VR2 eye setup tool.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }

                if let error = model.eyeSetupError {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .font(.callout)
                        .foregroundStyle(.orange)
                } else if let message = model.eyeSetupMessage {
                    Text(message).font(.callout).foregroundStyle(.secondary)
                }
            }
            .onChange(of: model.activeCalibrationTask) { _, _ in
                lensFitReference = nil
            }
        }
    }

    private func controls(installation: MonadoInstallation) -> some View {
        let busy = model.activeCalibrationTask != nil || model.busyAction != nil
        let unavailable = EyeSetup.unavailableReason(for: .calibrate, installation: installation)

        return VStack(alignment: .leading, spacing: 8) {
            Text("Check lens fit before calibrating eye tracking. Close other VR apps and use the right Sense controller to follow the headset prompts.")
                .font(.callout)
                .foregroundStyle(.secondary)

            HStack {
                Button("Check Lens Fit") { model.startEyeSetup(.ipd) }
                    .disabled(busy || EyeSetup.unavailableReason(for: .ipd, installation: installation) != nil)
                if model.supportsLiveGazeFit {
                    Button("Live Gaze Fit") { model.startEyeSetup(.ipdLive) }
                        .disabled(busy || EyeSetup.unavailableReason(for: .ipdLive, installation: installation) != nil)
                }
                Button("Calibrate Eyes") { model.startEyeSetup(.calibrate) }
                    .buttonStyle(.borderedProminent)
                    .disabled(busy || unavailable != nil)
                Button("Check Gaze") { model.startEyeSetup(.verify) }
                    .disabled(busy || EyeSetup.unavailableReason(for: .verify, installation: installation) != nil)
                if case .eyeSetup = model.activeCalibrationTask {
                    Button("Cancel") { model.cancelActiveCalibration() }
                }
            }

            if let unavailable {
                Text(unavailable).font(.callout).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private func statusView(_ status: EyeSetupStatus) -> some View {
        switch status.phase {
        case .waiting:
            ProgressView("Waiting for headset focus…").controlSize(.small)
        case .ipdCapture:
            if let target = status.lensTarget, let count = status.lensTargetCount, count > 1 {
                ProgressView("Learning gaze movement · target \(target) of \(count)")
                    .controlSize(.small)
            } else {
                ProgressView("Taking the centre reading. Keep looking at the cross.")
                    .controlSize(.small)
            }
        case .ipd, .ipdHeld, .ipdLive, .ipdRange:
            LabeledContent("Lens spacing") {
                Text(status.lensMM > 0 ? String(format: "%.0f mm", status.lensMM) : "Unavailable")
                    .monospacedDigit()
            }
            if status.lensCaptureRetry == true {
                Text("The reading was unstable. Check headset fit and pull the trigger to try again.")
                    .foregroundStyle(.orange)
            } else if status.phase == .ipdHeld {
                Text("Centre reading held. Look around to review it. Pull the right trigger to measure again.")
            } else if status.phase == .ipdLive {
                Text("Live offsets are adjusted for gaze within the range you just measured.")
            } else if status.phase == .ipdRange {
                Text("Showing the held centre reading while live gaze compensation is unavailable.")
            }
            centringView(status)
        case .tracking:
            Text("Waiting for eye tracking. Look straight ahead and check the headset fit.")
        case .ready:
            Text("Pull the right trigger in the headset to begin.")
        case .sampling, .repeat:
            ProgressView(
                "Targets captured \(status.completedTargets) of \(status.targetCount)",
                value: Double(status.completedTargets), total: Double(max(1, status.targetCount))
            )
            if status.phase == .repeat {
                Text("Repeating this target. Hold your gaze on the marker.")
                    .foregroundStyle(.secondary)
            }
        case .retry:
            Text("The targets didn’t produce a reliable fit. Adjust the headset and try again.")
                .foregroundStyle(.orange)
        case .review:
            Text(String(format: "Target fit %.1f° RMS. Pull the right trigger to save.", status.fitRMSDegrees))
        case .verify:
            Text("Look at the marks in the headset and check that the gaze marker follows.")
        case .saved, .done, .cancelled:
            EmptyView()
        }
    }
    @ViewBuilder
    private func centringView(_ status: EyeSetupStatus) -> some View {
        if status.centringAvailable == true {
            HStack(spacing: 20) {
                centringIndicator("Left eye", current: status.leftCentring, reference: lensFitReference?.leftCentring)
                centringIndicator("Right eye", current: status.rightCentring, reference: lensFitReference?.rightCentring)
            }
            Text("Offsets from each lens centre. Positive X is right and positive Y is up. Green marks the provisional ±2 mm target on both axes.")
                .font(.callout)
                .foregroundStyle(.secondary)
            Button(lensFitReference == nil ? "Set Reference" : "Update Reference") {
                lensFitReference = status
            }
            .disabled(status.leftCentring == nil || status.rightCentring == nil)
            if let reference = lensFitReference {
                if reference.lensMM > 0 && status.lensMM > 0 {
                    Text(String(format: "Lens spacing change %+.1f mm", status.lensMM - reference.lensMM))
                        .font(.callout)
                        .monospacedDigit()
                }
                Text("Turn the dial slightly, then take a new centre reading or use Live Gaze Fit. The horizontal offsets should move in opposite directions. Restore the dial, then gently shift the headset and check that both offsets move together.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        } else if status.centringAvailable == false {
            Text("Per-eye measurements are unavailable. Check that Monado supports lens centring and eye tracking is enabled.")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }

    private func centringIndicator(_ title: String, current: EyeCentringOffset?, reference: EyeCentringOffset?) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.subheadline.weight(.semibold))
            HStack(spacing: 8) {
                ZStack {
                    RoundedRectangle(cornerRadius: 5).strokeBorder(.secondary, lineWidth: 1).frame(width: 22, height: 22)
                    Circle().fill(.secondary).frame(width: 3, height: 3)
                    if let current {
                        Circle().fill(current.withinTarget ? Color.green : Color.orange)
                            .frame(width: 7, height: 7)
                            .offset(
                                x: CGFloat(min(5, max(-5, current.xMM))) * 5,
                                y: CGFloat(min(5, max(-5, -current.yMM))) * 5
                            )
                    }
                }
                .frame(width: 58, height: 58)
                .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 4) {
                    Text(current.map { String(format: "X %+.1f   Y %+.1f mm", $0.xMM, $0.yMM) } ?? "No valid sample")
                    if let current, let reference {
                        Text(String(format: "ΔX %+.1f   ΔY %+.1f", current.xMM - reference.xMM, current.yMM - reference.yMM))
                            .foregroundStyle(.secondary)
                    }
                }
                .font(.callout)
                .monospacedDigit()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

}
