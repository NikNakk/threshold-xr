import AppKit
import SwiftUI
import ThresholdCore
import UniformTypeIdentifiers

/// Play-area setup, live stereo room scanning, and 4-camera Sense 6DoF self-calibration on the Headset page.
struct HeadsetCalibrationSection: View {
    @Environment(AppModel.self) private var model
    @State private var chosenNominalURL: URL?

    var body: some View {
        if let status = model.monado {
            playAreaSection(status)
            senseCalibrationSection(status)
        }
    }

    // MARK: Play Area

    @ViewBuilder
    private func playAreaSection(_ status: MonadoStatus) -> some View {
        let caps = model.calibrationCapabilities
        let prereqs = model.playAreaPrerequisites
        let isBusy = model.activeCalibrationTask != nil || model.busyAction != nil

        Section("Play Area") {
            LabeledContent("Boundary") {
                if !prereqs.isReady {
                    StatusPill(text: "Passthrough Off", tone: .inactive)
                } else if let saved = model.savedPlayArea {
                    StatusPill(text: "\(saved.points.count)-point boundary", tone: .good)
                } else {
                    StatusPill(text: "Not Set Up", tone: .neutral)
                }
            }

            if let saved = model.savedPlayArea {
                LabeledContent("Floor height") {
                    Text(String(format: "%.2f m (tracking origin)", saved.floorY))
                        .foregroundStyle(.secondary)
                }
                if let modified = saved.modified {
                    LabeledContent("Last saved") {
                        Text(modified.formatted(date: .abbreviated, time: .shortened))
                            .foregroundStyle(.secondary)
                    }
                }
            }

            if !caps.supportsPlayArea {
                Text("The installed Monado build does not include play-area setup.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else if !prereqs.isReady {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Play-area setup uses your PS VR2 headset cameras to show your room in passthrough. Cameras only stream while passthrough is visible, and you can turn them back off as soon as setup finishes.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    HStack(spacing: 10) {
                        Button("Enable Cameras for Setup") {
                            Task { await model.enablePlayAreaPrerequisites(temporary: true) }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(isBusy)
                        Button("Enable & Keep Passthrough On") {
                            Task { await model.enablePlayAreaPrerequisites(temporary: false) }
                        }
                        .disabled(isBusy)
                    }
                }
            } else {
                if model.hasTemporaryPlayAreaCameras {
                    HStack(spacing: 10) {
                        Label("Headset cameras are enabled temporarily for setup.", systemImage: "camera")
                            .font(.callout)
                            .foregroundStyle(.orange)
                        Spacer()
                        Button("Turn Cameras Off") {
                            Task { await model.restoreTemporaryPlayAreaCameras() }
                        }
                        .disabled(isBusy)
                        Button("Keep Passthrough On") {
                            Task { await model.keepTemporaryPlayAreaCameras() }
                        }
                        .disabled(isBusy)
                    }
                    .padding(.vertical, 2)
                }
                Text(caps.supportsRoomScan
                     ? "Scan your room to detect the floor automatically and stage a clear play area, or draw the boundary manually with the right Sense controller."
                     : "In passthrough, aim the right Sense controller at the floor. Trigger adds a corner, Circle undoes, Cross confirms, and Options cancels.")
                    .font(.callout)
                    .foregroundStyle(.secondary)

                HStack(spacing: 10) {
                    if caps.supportsRoomScan {
                        Button("Scan Room & Set Up") { model.startRoomScanSetup() }
                            .buttonStyle(.borderedProminent)
                            .disabled(isBusy)
                    }
                    Button(caps.supportsRoomScan ? "Draw Manually" : "Draw Boundary") {
                        model.startPlayAreaEditor(reviewOnly: false)
                    }
                    .disabled(isBusy)

                    if model.savedPlayArea != nil {
                        Button("Review Saved") {
                            model.startPlayAreaEditor(reviewOnly: true)
                        }
                        .disabled(isBusy)
                    }

                    if model.activeCalibrationTask == .roomScanSetup
                        || model.activeCalibrationTask == .drawBoundary
                        || model.activeCalibrationTask == .reviewBoundary {
                        Button("Cancel") { model.cancelActiveCalibration() }
                    }
                }

                if model.activeCalibrationTask == .roomScanSetup, let progress = model.liveRoomScanProgress {
                    roomScanProgressView(progress)
                    if caps.supportsControllerFloor && !progress.candidateReady && progress.hasFloorY {
                        Text("If no boundary appears, aim at the floor and pull Trigger to draw its corners.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }
                if caps.supportsControllerFloor &&
                    (model.activeCalibrationTask == .roomScanSetup || model.activeCalibrationTask == .drawBoundary) {
                    Text("To set the floor by hand, rest the right Sense controller on it and click its stick. This clears any draft corners so you can redraw them at the new height.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }

            if isPlayAreaFeedback {
                feedbackView
            }
        }
    }

    private func roomScanProgressView(_ progress: RoomScanProgress) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 12) {
                ProgressView().controlSize(.small)
                Text("Keyframes: \(progress.keyframesFused)")
                Text("Triangles: \(progress.triangleCount)")
                Text(progress.hasFloorY ? String(format: "Floor: %.2f m", progress.floorY) : "Floor: detecting…")
                if progress.candidateReady {
                    StatusPill(text: "Boundary Ready", tone: .good)
                }
            }
            .font(.callout)
            .foregroundStyle(.secondary)
        }
    }

    // MARK: Sense 6DoF Calibration

    @ViewBuilder
    private func senseCalibrationSection(_ status: MonadoStatus) -> some View {
        let caps = model.calibrationCapabilities
        let env = status.installation.agent?.environment ?? [:]
        let sense6DoFEnabled = ["1", "true", "yes", "on"].contains((env["PSVR2_SENSE_6DOF"] ?? "").lowercased())
        let currentCalPath = env["PSVR2_SENSE_6DOF_CALIBRATION"]
        let nominalURL = chosenNominalURL ?? model.defaultNominalSenseCalibration
        let isBusy = model.activeCalibrationTask != nil || model.busyAction != nil

        Section("Sense 6DoF Calibration") {
            LabeledContent("Status") {
                if sense6DoFEnabled, let currentCalPath, !currentCalPath.isEmpty {
                    StatusPill(text: "Calibrated & Enabled", tone: .good)
                } else if let currentCalPath, !currentCalPath.isEmpty {
                    StatusPill(text: "File Configured", tone: .neutral)
                } else {
                    StatusPill(text: "Not Calibrated", tone: .inactive)
                }
            }

            if let currentCalPath, !currentCalPath.isEmpty {
                LabeledContent("Active file") {
                    Text(model.abbreviate(currentCalPath))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }

            if !caps.supportsSenseCalibration {
                Text("Requires a Monado build with `monado-ctl --sense-cal` and `monado-sense-calibrate`.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                Text("Refines 4-camera Sense controller optical tracking from a nominal PS VR2 calibration using privacy-safe LED centroids (zero camera images are stored).")
                    .font(.callout)
                    .foregroundStyle(.secondary)

                LabeledContent("Nominal prior") {
                    HStack(spacing: 8) {
                        if let nominalURL {
                            Text(model.abbreviate(nominalURL.path))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        } else {
                            Text("Not selected").foregroundStyle(.secondary)
                        }
                        Button("Choose…") { pickNominalCalibration() }
                            .disabled(isBusy)
                    }
                }

                HStack(spacing: 10) {
                    Button("Calibrate Sense Controllers") {
                        if let nominalURL {
                            model.startSenseCalibration(nominalURL: nominalURL)
                        }
                    }
                    .disabled(isBusy || nominalURL == nil)

                    if model.activeCalibrationTask == .senseCapture {
                        Button("Cancel") { model.cancelActiveCalibration() }
                    }

                    if let report = model.lastSenseCalReport, report.runtimeUsable, model.lastSenseCalOutputURL != nil {
                        Button("Apply & Reload Service") {
                            Task { await model.applySolvedSenseCalibration() }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(isBusy)
                    }
                }

                if model.activeCalibrationTask == .senseCapture, let progress = model.liveSenseCalProgress {
                    senseCaptureProgressView(progress)
                } else if model.activeCalibrationTask == .senseSolve {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Solving 4-camera extrinsics…").foregroundStyle(.secondary)
                    }
                }

                if !isPlayAreaFeedback {
                    feedbackView
                }
            }
        }
    }

    private func senseCaptureProgressView(_ progress: SenseCalCaptureProgress) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Frames: \(progress.frames) / \(SenseCalCaptureProgress.targetFrames)")
                    .font(.callout)
                Spacer()
                if progress.isReadyToSolve {
                    StatusPill(text: "Ready to Solve", tone: .good)
                }
            }
            ForEach(0..<min(4, progress.observations.count), id: \.self) { index in
                let count = progress.observations[index]
                let target = SenseCalCaptureProgress.targetObservationsPerCamera
                HStack(spacing: 8) {
                    Text("Camera \(index)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(width: 64, alignment: .leading)
                    ProgressView(value: Double(min(count, target)), total: Double(target))
                    Text("\(count)/\(target)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(count >= target ? .green : .secondary)
                        .frame(width: 44, alignment: .trailing)
                }
            }
        }
        .padding(.vertical, 4)
    }

    private var isPlayAreaFeedback: Bool {
        model.showsPlayAreaFeedback
    }

    @ViewBuilder
    private var feedbackView: some View {
        if let error = model.calibrationError {
            Label(error, systemImage: "exclamationmark.triangle")
                .font(.callout)
                .foregroundStyle(.orange)
        } else if let message = model.calibrationMessage {
            Text(message)
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }

    private func pickNominalCalibration() {
        let panel = NSOpenPanel()
        panel.title = "Choose Nominal PS VR2 Sense Calibration"
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        if panel.runModal() == .OK, let url = panel.url {
            chosenNominalURL = url
        }
    }
}
