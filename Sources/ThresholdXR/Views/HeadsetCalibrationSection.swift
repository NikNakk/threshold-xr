import AppKit
import SwiftUI
import ThresholdCore
import UniformTypeIdentifiers

/// Play-area setup and live room scanning on the Headset page.
struct HeadsetPlayAreaSection: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if model.monado != nil { section }
    }

    @ViewBuilder
    private var section: some View {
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
                if model.showDeveloperOptions {
                    LabeledContent("Floor height") {
                        Text(String(format: "%.2f m (tracking origin)", saved.floorY))
                            .foregroundStyle(.secondary)
                    }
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

            MonadoSettingRows(page: .headset, group: "Play Area")

            if model.showsPlayAreaFeedback {
                CalibrationFeedback()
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
}

/// Whether the controllers are tracked, and calibrating them to this headset.
struct HeadsetControllersSection: View {
    @Environment(AppModel.self) private var model
    @State private var chosenNominalURL: URL?

    var body: some View {
        if model.monado?.installation.isInstalled == true { section }
    }

    @ViewBuilder
    private var section: some View {
        let caps = model.calibrationCapabilities
        let calibration = model.controllerCalibration
        let nominalURL = chosenNominalURL ?? model.defaultNominalSenseCalibration
        let isBusy = model.activeCalibrationTask != nil || model.busyAction != nil

        Section("Controllers") {
            LabeledContent {
                status(calibration)
            } label: {
                Text("Position tracking")
                Text(explanation(calibration)).fixedSize(horizontal: false, vertical: true)
            }

            if caps.supportsSenseCalibration {
                if nominalURL == nil || model.showAdvancedSettings {
                    LabeledContent("Start calibrating from") {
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
                }

                HStack(spacing: 10) {
                    Button("Calibrate Controllers") {
                        if let nominalURL {
                            model.startSenseCalibration(nominalURL: nominalURL)
                        }
                    }
                    .disabled(isBusy || nominalURL == nil)

                    if model.activeCalibrationTask == .senseCapture {
                        Button("Cancel") { model.cancelActiveCalibration() }
                    }

                    if let report = model.lastSenseCalReport, report.runtimeUsable, model.lastSenseCalOutputURL != nil {
                        Button("Use This Calibration") {
                            Task { await model.applySolvedSenseCalibration() }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(isBusy)
                        .help("Reloads the VR service, which ends VR in any game that is running.")
                    }
                }

                if model.activeCalibrationTask == .senseCapture, let progress = model.liveSenseCalProgress {
                    senseCaptureProgressView(progress)
                } else if model.activeCalibrationTask == .senseSolve {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Working out the calibration…").foregroundStyle(.secondary)
                    }
                }

                if !model.showsPlayAreaFeedback {
                    CalibrationFeedback()
                }
            }

            MonadoSettingRows(page: .headset, group: "Controllers")
        }
    }

    private var isOff: Bool { model.shownSetting("monado.sense6DoF") == .bool(false) }

    @ViewBuilder
    private func status(_ calibration: ControllerCalibration) -> some View {
        if isOff {
            StatusPill(text: "Off", tone: .inactive)
        } else {
            switch calibration {
            case .own: StatusPill(text: "Calibrated", tone: .good)
            case .chosen: StatusPill(text: "On", tone: .good)
            case .starting: StatusPill(text: "On, Not Calibrated", tone: .neutral)
            case .missing, .none: StatusPill(text: "Not Working", tone: .caution)
            }
        }
    }

    private func explanation(_ calibration: ControllerCalibration) -> String {
        if isOff {
            return "Games know which way the controllers point, but not where they are. Turn on “Track where the controllers are” with Show Advanced."
        }
        return switch calibration {
        case .own: "The controllers are calibrated to this headset."
        case let .chosen(url): "Using the calibration file \(url.lastPathComponent)."
        case .starting: "The controllers work with a calibration made on another headset. Calibrate them to yours for more precise hands. No camera images are saved."
        case let .missing(url): "The calibration file \(url.lastPathComponent) is missing, so games can't tell where the controllers are. Calibrate again, or reset the file with Show Advanced."
        case .none: "These VR components have no starting calibration, so games can't tell where the controllers are. Install newer components, or choose a file."
        }
    }

    private func senseCaptureProgressView(_ progress: SenseCalCaptureProgress) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Frames: \(progress.frames) / \(SenseCalCaptureProgress.targetFrames)")
                    .font(.callout)
                Spacer()
                if progress.isReadyToSolve {
                    StatusPill(text: "Ready", tone: .good)
                }
            }
            ForEach(0..<min(4, progress.observations.count), id: \.self) { index in
                let count = progress.observations[index]
                let target = SenseCalCaptureProgress.targetObservationsPerCamera
                HStack(spacing: 8) {
                    Text("Camera \(index + 1)")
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

    private func pickNominalCalibration() {
        let panel = NSOpenPanel()
        panel.title = "Choose a Starting Calibration"
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        if panel.runModal() == .OK, let url = panel.url {
            chosenNominalURL = url
        }
    }
}

/// What the last calibration or play-area step said.
private struct CalibrationFeedback: View {
    @Environment(AppModel.self) private var model

    var body: some View {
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
}
