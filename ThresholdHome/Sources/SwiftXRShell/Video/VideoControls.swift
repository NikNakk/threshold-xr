import Foundation
import SwiftUI

@MainActor
enum VideoControlCommand {
    case togglePlayback
    case seekBy(Double)
    case seekTo(Double)
    case setVolume(Float)
    case recenter
    case setProjection(VideoProjectionMode)
    case setStereoLayout(VideoStereoLayout)
    case setStabilization(INSVStabilization)
    case toggleINSVSeamOverlay
    /// Start (or resume) the playing clip's depth track, ahead of any other.
    case generateDepth
    case pauseDepth
    /// The first press arms it; a second within a few seconds deletes the playing clip's depth track.
    case deleteDepth
    case showFiles
    case showYouTube
    case home
}

@MainActor
final class VideoControlsModel: ObservableObject {
    @Published var title: String
    @Published var isPlaying = false
    @Published var currentTime: Double = 0
    @Published var duration: Double = 0
    @Published var volume: Double = 1
    @Published var projectionMode: VideoProjectionMode
    @Published var stereoLayout: VideoStereoLayout
    @Published var spatialAudioEnabled = false
    @Published var isScrubbing = false
    @Published var insvModes: [INSVStabilization] = []
    @Published var insvStabilization: INSVStabilization = .off
    @Published var insvSeamOverlay = false
    /// The playing A1 original, when depth can be made for it.
    @Published var depthClip: String?
    /// Expected size and generation time of its depth track.
    @Published var depthEstimate: (bytes: Double, seconds: Double)?
    @Published var depthDeleteArmed = false

    var commandHandler: ((VideoControlCommand) -> Void)?

    init(title: String, projectionMode: VideoProjectionMode, stereoLayout: VideoStereoLayout = .mono) {
        self.title = title
        self.projectionMode = projectionMode
        self.stereoLayout = stereoLayout
    }

    func update(
        isPlaying: Bool,
        currentTime: Double,
        duration: Double,
        volume: Float,
        projectionMode: VideoProjectionMode,
        stereoLayout: VideoStereoLayout,
        spatialAudioEnabled: Bool
    ) -> Bool {
        var changed = false
        if self.isPlaying != isPlaying { self.isPlaying = isPlaying; changed = true }
        if !isScrubbing, abs(self.currentTime - currentTime) >= 0.20 {
            self.currentTime = currentTime; changed = true
        }
        if abs(self.duration - duration) >= 0.01 { self.duration = duration; changed = true }
        let newVolume = Double(volume)
        if abs(self.volume - newVolume) >= 0.005 { self.volume = newVolume; changed = true }
        if self.projectionMode != projectionMode { self.projectionMode = projectionMode; changed = true }
        if self.stereoLayout != stereoLayout { self.stereoLayout = stereoLayout; changed = true }
        if self.spatialAudioEnabled != spatialAudioEnabled {
            self.spatialAudioEnabled = spatialAudioEnabled; changed = true
        }
        return changed
    }

    func send(_ command: VideoControlCommand) { commandHandler?(command) }
}

@MainActor
struct VideoControlsView: View {
    @ObservedObject var model: VideoControlsModel

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 30, style: .continuous)
                .fill(.black.opacity(0.90))
            RoundedRectangle(cornerRadius: 30, style: .continuous)
                .stroke(.white.opacity(0.22), lineWidth: 1.7)

            VStack(spacing: 20) {
                HStack(spacing: 14) {
                    VStack(alignment: .leading, spacing: 5) {
                        Text(model.title)
                            .font(.system(size: 26, weight: .semibold))
                            .lineLimit(1)
                        HStack(spacing: 10) {
                            Text(model.projectionMode.description)
                            Text("•")
                            Text(model.stereoLayout.description)
                            if model.spatialAudioEnabled {
                                Label("Spatial", systemImage: "spatialaudio")
                            }
                        }
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(.white.opacity(0.70))
                    }
                    Spacer()
                    Button { model.send(.home) } label: {
                        Label("Home", systemImage: "house.fill")
                    }
                    Button { model.send(.showFiles) } label: {
                        Label("Files", systemImage: "folder.fill")
                    }
                    Button { model.send(.showYouTube) } label: {
                        Label("YouTube", systemImage: "play.rectangle.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    Button {
                        ShellStageAnchor.shared.requestRecenter()
                        model.send(.recenter)
                    } label: {
                        Label("Recenter", systemImage: "scope")
                    }
                    .buttonStyle(.bordered)
                }

                HStack(spacing: 14) {
                    Text(Self.timeString(model.currentTime))
                        .font(.system(size: 17, weight: .medium, design: .monospaced))
                        .monospacedDigit()
                        .frame(width: 76, alignment: .trailing)
                    Slider(
                        value: Binding(get: { model.currentTime }, set: { model.currentTime = $0 }),
                        in: 0...max(model.duration, 0.001),
                        onEditingChanged: { editing in
                            model.isScrubbing = editing
                            if !editing { model.send(.seekTo(model.currentTime)) }
                        }
                    )
                    Text(Self.timeString(model.duration))
                        .font(.system(size: 17, weight: .medium, design: .monospaced))
                        .monospacedDigit()
                        .frame(width: 76, alignment: .leading)
                }

                HStack(spacing: 18) {
                    Button { model.send(.seekBy(-15)) } label: { Label("15", systemImage: "gobackward.15") }
                    Button { model.send(.togglePlayback) } label: {
                        Image(systemName: model.isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: 22, weight: .semibold))
                            .frame(width: 42)
                    }
                    .buttonStyle(.borderedProminent)
                    Button { model.send(.seekBy(15)) } label: { Label("15", systemImage: "goforward.15") }
                    Spacer()
                    Image(systemName: "speaker.fill")
                        .font(.system(size: 17))
                    Slider(
                        value: Binding(
                            get: { model.volume },
                            set: { value in
                                model.volume = value
                                model.send(.setVolume(Float(value)))
                            }
                        ),
                        in: 0...1
                    )
                    .frame(width: 190)
                    Text("\(Int(model.volume * 100))%")
                        .font(.system(size: 16, weight: .medium, design: .monospaced))
                        .monospacedDigit()
                        .frame(width: 54, alignment: .trailing)
                }
                .buttonStyle(.bordered)

                if model.projectionMode == .insv {
                    HStack(spacing: 11) {
                        Text("Stabilization")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.68))
                        ForEach(model.insvModes, id: \.self) { mode in
                            Button(mode.rawValue) { model.send(.setStabilization(mode)) }
                                .tint(model.insvStabilization == mode ? .accentColor : .gray)
                        }
                        Spacer()
                        Button(model.insvSeamOverlay ? "Hide Seam" : "Show Seam") { model.send(.toggleINSVSeamOverlay) }
                    }
                    .buttonStyle(.borderedProminent)
                    if let clip = model.depthClip {
                        VideoDepthRow(model: model, clip: clip)
                    }
                } else {
                    HStack(spacing: 11) {
                        Text("Projection")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.68))
                            .frame(width: 92, alignment: .leading)
                        projectionButton("Flat", .flat)
                        projectionButton("VR180", .vr180Equirect)
                        projectionButton("Fisheye", .vr180Fisheye)
                        projectionButton("EAC360", .eac360)
                        projectionButton("360", .equirect360)
                        Spacer()
                    }

                    HStack(spacing: 11) {
                        Text("Stereo")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.68))
                            .frame(width: 92, alignment: .leading)
                        stereoButton(.mono)
                        stereoButton(.sideBySide)
                        stereoButton(.topBottom)
                        Spacer()
                    }
                }
            }
            .foregroundStyle(.white)
            .controlSize(.large)
            .padding(30)
        }
        .frame(width: 1220, height: 500)
        .padding(8)
    }

    @ViewBuilder
    private func projectionButton(_ title: String, _ mode: VideoProjectionMode) -> some View {
        if model.projectionMode == mode {
            Button(title) {
                model.send(.setProjection(mode))
            }
            .buttonStyle(.borderedProminent)
        } else {
            Button(title) {
                model.projectionMode = mode
                model.send(.setProjection(mode))
            }
            .buttonStyle(.bordered)
        }
    }

    @ViewBuilder
    private func stereoButton(_ layout: VideoStereoLayout) -> some View {
        if model.stereoLayout == layout {
            Button(layout.shortLabel) {
                model.send(.setStereoLayout(layout))
            }
            .buttonStyle(.borderedProminent)
        } else {
            Button(layout.shortLabel) {
                model.stereoLayout = layout
                model.send(.setStereoLayout(layout))
            }
            .buttonStyle(.bordered)
        }
    }

    private static func timeString(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "0:00" }
        let total = Int(seconds.rounded(.down))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        if hours > 0 { return String(format: "%d:%02d:%02d", hours, minutes, secs) }
        return String(format: "%d:%02d", minutes, secs)
    }
}

/// The playing clip's depth track: an offer to make it (with its size), progress while it is made,
/// and pause, resume and delete.
@MainActor
private struct VideoDepthRow: View {
    @ObservedObject var model: VideoControlsModel
    @ObservedObject private var depth = INSVDepthLibrary.shared
    let clip: String

    var body: some View {
        let state = depth.state(for: clip)
        HStack(spacing: 11) {
            Text("Depth")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.white.opacity(0.68))
            switch state {
            case .none:
                Button { model.send(.generateDepth) } label: {
                    Label(generateTitle, systemImage: "cube.transparent")
                }
                .buttonStyle(.borderedProminent)
                .disabled(!depth.isAvailable)
                if !depth.isAvailable { detail("DA360 model not installed") }
                Spacer()
            case .queued, .hashing:
                ProgressView().controlSize(.small)
                detail(state == .hashing ? "Reading the clip…" : queuedText)
                Spacer()
                Button("Cancel") { model.send(.pauseDepth) }.buttonStyle(.bordered)
            case let .generating(fraction, secondsLeft):
                ProgressView(value: fraction).frame(width: 300).tint(.accentColor)
                detail(progressText(fraction, secondsLeft))
                Spacer()
                Button { model.send(.pauseDepth) } label: { Label("Pause", systemImage: "pause.fill") }
                    .buttonStyle(.bordered)
                deleteButton
            case let .paused(fraction):
                if let fraction { ProgressView(value: fraction).frame(width: 300).tint(.gray) }
                detail(pausedText(fraction))
                Spacer()
                Button { model.send(.generateDepth) } label: { Label("Resume", systemImage: "play.fill") }
                    .buttonStyle(.borderedProminent)
                deleteButton
            case .ready:
                Label("Ready", systemImage: "cube.fill").foregroundStyle(.green)
                    .font(.system(size: 16, weight: .semibold))
                detail(sizeText)
                Spacer()
                deleteButton
            case let .failed(message):
                Label("Failed", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red)
                    .font(.system(size: 16, weight: .semibold))
                detail(message).lineLimit(1)
                Spacer()
                Button("Retry") { model.send(.generateDepth) }.buttonStyle(.borderedProminent)
                deleteButton
            }
        }
    }

    private var deleteButton: some View {
        Button(role: .destructive) { model.send(.deleteDepth) } label: {
            Label(model.depthDeleteArmed ? "Confirm delete" : "Delete", systemImage: "trash")
        }
        .buttonStyle(.borderedProminent)
        .tint(model.depthDeleteArmed ? .red : .gray)
    }

    private func detail(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 15, weight: .medium))
            .foregroundStyle(.white.opacity(0.75))
            .monospacedDigit()
    }

    private var generateTitle: String {
        guard let estimate = model.depthEstimate, estimate.bytes > 0 else { return "Generate depth" }
        return "Generate depth (≈\(Int64(estimate.bytes).depthSizeLabel), ~\(depthDurationLabel(estimate.seconds)))"
    }

    private var sizeText: String { depth.trackBytes(forClip: clip)?.depthSizeLabel ?? "" }

    private var queuedText: String {
        guard let other = depth.runningClip, other != clip else { return "Queued" }
        return "Queued after \(URL(fileURLWithPath: other).lastPathComponent)"
    }

    private func progressText(_ fraction: Double, _ secondsLeft: Double?) -> String {
        var parts = [String(format: "%.0f%%", fraction * 100)]
        if let secondsLeft { parts.append("\(depthDurationLabel(secondsLeft)) left") }
        if let bytes = depth.trackBytes(forClip: clip) {
            // The final size, extrapolated once a few percent is written.
            parts.append(fraction > 0.05 ? "\(bytes.depthSizeLabel) of ~\(Int64(Double(bytes) / fraction).depthSizeLabel)"
                                         : bytes.depthSizeLabel)
        }
        return parts.joined(separator: " · ")
    }

    private func pausedText(_ fraction: Double?) -> String {
        var parts = ["Paused" + (fraction.map { String(format: " at %.0f%%", $0 * 100) } ?? "")]
        if !sizeText.isEmpty { parts.append(sizeText) }
        return parts.joined(separator: " · ")
    }
}
