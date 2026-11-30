import AppKit
import SwiftUI
import ThresholdCore

struct SessionRecordingView: View {
    @Environment(\.dismiss) private var dismiss
    let target: LaunchTarget
    let context: DiscoveryContext

    @State private var options = SessionRecording.Options()
    @State private var session: SessionRecording?
    @State private var report: URL?
    @State private var busy = false
    @State private var confirmStart = false
    @State private var confirmFinish = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Record a Session").font(.title2.bold())
            Text(target.title).foregroundStyle(.secondary)
            if session == nil && report == nil {
                Form {
                    Section("Headset") {
                        Toggle("Use the simulator for this session", isOn: $options.simulator)
                        if options.simulator {
                            Toggle("Rotate view", isOn: $options.rotate)
                            TextField("Pitch (degrees)", value: $options.pitch, format: .number)
                        }
                    }
                    Section("KosmicKrisp diagnostics") {
                        Toggle("Disable foveation maps", isOn: $options.noMaps)
                        Toggle("Always sample the first mip level", isOn: $options.forceLOD0)
                        TextField("LOD bias", value: $options.lodBias, format: .number)
                        TextField("Vulkan formats to exclude", text: $options.excludeFormats)
                        TextField("Image IDs to watch", text: $options.watchResources)
                    }
                }
                .formStyle(.grouped)
                .disabled(busy)
            } else if session != nil {
                Text("Mark a moment in the running game to capture a frame and the shaders used to draw it.")
                Spacer()
            } else {
                Text("Recording saved.")
                Spacer()
            }
            if let error { Text(error).foregroundStyle(.red).textSelection(.enabled) }
            HStack {
                if busy { ProgressView().controlSize(.small) }
                Spacer()
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction).disabled(session != nil || busy)
                if let report {
                    Button("Show Recording") { NSWorkspace.shared.activateFileViewerSelecting([report]) }
                } else if let session {
                    Button("Mark") {
                        do { try session.mark() } catch { self.error = error.localizedDescription }
                    }
                    Button("Finish Recording") {
                        if session.usesTemporarySimulator { confirmFinish = true }
                        else { finish() }
                    }
                } else {
                    Button("Start Recording and Launch Game") {
                        if options.simulator { confirmStart = true } else { start() }
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
            .disabled(busy)
        }
        .padding(20)
        .frame(width: 565, height: 450)
        .interactiveDismissDisabled(session != nil || busy)
        .confirmationDialog("Switch Monado to the simulator?", isPresented: $confirmStart) {
            Button("Switch and Record", role: .destructive) { start() }
        } message: { Text("Changing the service interrupts running XR sessions.") }
        .confirmationDialog("Finish and restore the headset?", isPresented: $confirmFinish) {
            Button("Finish and Restore", role: .destructive) { finish() }
        } message: { Text("Restoring the headset disconnects the game from the simulator.") }
    }

    private func start() {
        guard let id = target.steamAppID else { return }
        busy = true
        error = nil
        Task {
            defer { busy = false }
            do {
                session = try await SessionRecording.start(context: context, appID: id, steamFolder: target.steamInstallFolder,
                                                           options: options)
                guard NSWorkspace.shared.open(target.url) else {
                    finish()
                    return
                }
            } catch { self.error = error.localizedDescription }
        }
    }

    private func finish() {
        guard let session else { return }
        busy = true
        Task {
            defer { self.session = nil; busy = false }
            do {
                try await session.finish()
                report = session.report
            } catch { self.error = error.localizedDescription }
        }
    }
}
