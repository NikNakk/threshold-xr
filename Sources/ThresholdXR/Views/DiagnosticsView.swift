import SwiftUI
import ThresholdCore

struct DiagnosticsView: View {
    @Environment(AppModel.self) private var model
    @State private var tab = Tab.serviceLog
    @State private var logText = ""
    @State private var logFile: URL?

    enum Tab: String, CaseIterable, Identifiable {
        case serviceLog = "Service Log"
        case activity = "Activity"
        case runtime = "Headset & Games"
        case environment = "Environment"
        var id: String { rawValue }
    }

    var body: some View {
        VStack(spacing: 0) {
            Picker("", selection: $tab) {
                ForEach(Tab.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(12)

            switch tab {
            case .serviceLog: serviceLog
            case .activity: activityLog
            case .runtime: RuntimeDetailsView()
            case .environment: environment
            }
        }
        .toolbar {
            ToolbarItem {
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(DiagnosticReport.make(model: model), forType: .string)
                    model.record(.info, "Copied a diagnostic report to the clipboard.")
                } label: {
                    Label("Copy Report", systemImage: "doc.on.clipboard")
                }
                .help("Copy a plain-text diagnostic report")
            }
        }
    }

    // MARK: Service log

    private var serviceLog: some View {
        VStack(spacing: 0) {
            HStack {
                Picker("Log", selection: $logFile) {
                    ForEach(model.monado?.installation.serviceLogURLs ?? [], id: \.self) { url in
                        Text(url.lastPathComponent).tag(Optional(url))
                    }
                }
                .frame(maxWidth: 320)
                Spacer()
                Button("Reload") { loadLog() }
                if let logFile {
                    Button("Open in Console") { model.open(logFile.path) }
                }
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 8)

            ScrollViewReader { proxy in
                ScrollView {
                    Text(logText.isEmpty ? "No log output." : logText)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                    Color.clear.frame(height: 1).id("end")
                }
                .background(.background.secondary)
                .onChange(of: logText) { proxy.scrollTo("end") }
                .onAppear { proxy.scrollTo("end") }
            }
        }
        .onAppear {
            if logFile == nil { logFile = model.monado?.installation.serviceLogURLs.first }
            loadLog()
        }
        .onChange(of: logFile) { loadLog() }
    }

    private func loadLog() {
        guard let logFile else { logText = ""; return }
        logText = FileProbe.tail(logFile, maxBytes: 128 * 1024) ?? "The log file \(logFile.path) could not be read."
    }

    // MARK: Activity

    private var activityLog: some View {
        List(model.activity.reversed()) { entry in
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: icon(entry.level)).foregroundStyle(color(entry.level))
                Text(entry.date.formatted(date: .omitted, time: .standard))
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                Text(entry.message).textSelection(.enabled)
            }
        }
    }

    private func icon(_ level: ActivityEntry.Level) -> String {
        switch level { case .info: "info.circle"; case .warning: "exclamationmark.triangle"; case .error: "xmark.octagon" }
    }

    private func color(_ level: ActivityEntry.Level) -> Color {
        switch level { case .info: .secondary; case .warning: .orange; case .error: .red }
    }

    // MARK: Environment

    @ViewBuilder
    private var environment: some View {
        if let status = model.monado {
            Form {
                Section("LaunchAgent") {
                    LabeledContent("Label", value: MonadoInstallation.serviceLabel)
                    LabeledContent("Property list") { PathText(path: status.installation.agentPlistURL.path) }
                    if let job = status.job {
                        LabeledContent("Runs", value: job.runs.map(String.init) ?? "—")
                        LabeledContent("Last exit", value: [job.lastExitCode, job.lastTerminatingSignal].compactMap { $0 }.joined(separator: ", "))
                        LabeledContent("Mach services", value: job.machServices.joined(separator: ", "))
                    }
                    if let error = status.jobError {
                        Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                    }
                    LabeledContent("IPC socket") { PathText(path: status.socketPath, exists: status.socketFileExists) }
                    if let sockets = status.sockets {
                        LabeledContent("Listening", value: sockets.listeningPaths.isEmpty ? "No" : sockets.listeningPaths.joined(separator: ", "))
                        LabeledContent("Connected sockets", value: String(sockets.connectedCount))
                    }
                }
                Section("OpenXR runtime search") {
                    LabeledContent("Session XR_RUNTIME_JSON", value: status.registration.sessionOverride ?? "Not set")
                    LabeledContent("This app's XR_RUNTIME_JSON", value: status.registration.processOverride ?? "Not set")
                    ForEach(status.registration.candidates) { candidate in
                        VStack(alignment: .leading, spacing: 2) {
                            HStack {
                                Image(systemName: candidate.exists ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(candidate.exists ? .green : .secondary)
                                Text(candidate.source.rawValue).font(.callout)
                                Spacer()
                                if let name = candidate.manifest?.name { Text(name).foregroundStyle(.secondary) }
                            }
                            PathText(path: candidate.url.path, exists: candidate.exists)
                            if let target = candidate.symlinkTarget {
                                Text("→ \(model.abbreviate(target))").font(.caption.monospaced()).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                Section("Client session variables (set at login)") {
                    let variables = status.installation.clientSessionVariables
                    if variables.isEmpty { Text("None").foregroundStyle(.secondary) }
                    ForEach(variables.sorted(by: { $0.key < $1.key }), id: \.key) { key, value in
                        LabeledContent(key) { Text(value).font(.caption.monospaced()).textSelection(.enabled) }
                    }
                }
                Section("Loaded service environment") {
                    let env = status.job?.environment ?? [:]
                    if env.isEmpty { Text("Not loaded").foregroundStyle(.secondary) }
                    ForEach(env.sorted(by: { $0.key < $1.key }), id: \.key) { key, value in
                        LabeledContent(key) { Text(value).font(.caption.monospaced()).textSelection(.enabled) }
                    }
                }
            }
            .formStyle(.grouped)
        }
    }
}

/// The headset's USB devices, and what Monado reports about its devices and connected games.
private struct RuntimeDetailsView: View {
    @Environment(AppModel.self) private var model
    @State private var confirmQuery = false

    var body: some View {
        Form {
            if let status = model.monado {
                Section("USB") {
                    if let headset = status.headsetUSB.headset {
                        LabeledContent("Headset", value: describe(headset))
                    } else {
                        LabeledContent("Headset", value: "Not connected")
                    }
                    ForEach(status.headsetUSB.otherDevices, id: \.self) { device in
                        LabeledContent("Other device", value: describe(device))
                    }
                }
                Section {
                    details(status)
                } header: {
                    HStack {
                        Text("Devices and games")
                        Spacer()
                        Button("Read Now…") { confirmQuery = true }
                            .disabled(status.runtimeState != .ready || model.busyAction != nil)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .confirmationDialog("Read Monado's devices now?", isPresented: $confirmQuery) {
            Button("Read") { model.perform(.query) }
        } message: {
            Text("Threshold XR will briefly connect as a Monado client. If no other application is connected and idle exit is on, Monado will stop a few seconds afterwards.")
        }
    }

    private func describe(_ device: USBDeviceInfo) -> String {
        String(format: "%04X:%04X", device.vendorID, device.productID) + (device.productName.map { " · \($0)" } ?? "")
    }

    @ViewBuilder
    private func details(_ status: MonadoStatus) -> some View {
        switch status.runtimeQuery {
        case let .succeeded(snapshot):
            LabeledContent("libmonado API", value: snapshot.apiVersion)
            LabeledContent("Read at", value: snapshot.takenAt.formatted(date: .omitted, time: .standard))
            ForEach(snapshot.devices) { device in
                LabeledContent(device.isHead ? "Head device" : "Device \(device.index)") {
                    Text([device.name, device.serial].compactMap { $0 }.joined(separator: " · "))
                }
            }
            ForEach(snapshot.clients) { client in
                LabeledContent("Client \(client.id)") {
                    HStack {
                        Text(client.name.isEmpty ? "Unnamed" : client.name)
                        if client.flags.contains(.primaryApplication) { StatusPill(text: "Primary", tone: .good) }
                        if client.flags.contains(.sessionFocused) { StatusPill(text: "Focused", tone: .neutral) }
                        if client.flags.contains(.sessionOverlay) { StatusPill(text: "Overlay", tone: .inactive) }
                    }
                }
            }
        case let .notAttempted(reason):
            Text(reason).foregroundStyle(.secondary)
        case let .failed(message):
            Label(message, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
        }
    }
}

/// A plain-text summary for bug reports.
@MainActor
enum DiagnosticReport {
    static func make(model: AppModel) -> String {
        var lines = ["Threshold XR diagnostic report", "Generated \(Date().formatted())", ""]
        if let status = model.monado {
            lines.append("Monado")
            lines.append("  Installed: \(status.installSummary.0) — \(status.installSummary.1)")
            lines.append("  Prefix: \(status.installation.prefix?.path ?? "—")")
            lines.append("  Service: \(status.serviceSummary.0) — \(status.serviceSummary.1)")
            lines.append("  Runtime: \(status.runtimeSummary.0) — \(status.runtimeSummary.1)")
            lines.append("  Headset: \(status.headsetSummary.0) — \(status.headsetSummary.1)")
            lines.append("  System runtime is Monado: \(status.isSystemRuntime)")
            lines.append("  Session XR_RUNTIME_JSON: \(status.registration.sessionOverride ?? "unset")")
            lines.append("  Pending reload: \(status.pendingEnvironmentChanges.joined(separator: ", "))")
            lines.append("")
        }
        let audio = model.headsetAudioState
        lines.append("Headset audio")
        lines.append("  Route: \(audio.routingStatus) (automatic: \(audio.automaticRouting))")
        lines.append("  Selected UID: \(audio.selectedUID ?? "none")")
        lines.append("  Default output UID: \(audio.defaultOutputUID ?? "none")")
        lines.append("  Headset level: \(audio.level.volume.formatted(.percent)) (muted: \(audio.level.muted))")
        lines.append("  Software tap: \(audio.tapStatus.rawValue)")
        if let metrics = audio.tapMetrics {
            let latency = metrics.estimatedLatencyMS.map { String(format: "%.2f ms", $0) } ?? "unavailable"
            lines.append("  Last tap counters: \(metrics.callbacks) callbacks, \(metrics.underruns) buffer underruns, \(metrics.discontinuities) discontinuities")
            lines.append("  HAL input-to-output timestamp estimate: \(latency)")
        }
        if let error = audio.error { lines.append("  Error: \(error)") }
        for device in audio.devices {
            let rate = device.sampleRate.formatted(.number.precision(.fractionLength(0)))
            let buffer = device.bufferFrames.map(String.init) ?? "unknown"
            lines.append("  \(device.name) [\(device.uid)] \(device.manufacturer) \(device.transport), \(rate) Hz, \(buffer) buffer frames")
            lines.append("    \(device.outputChannels) out / \(device.inputChannels < 0 ? "unknown" : String(device.inputChannels)) in, \(device.outputStreams) output streams")
            lines.append("    Native volume: \(device.nativeVolume) · native mute: \(device.nativeMute) · software eligible: \(device.softwareAvailable)")
            for format in device.streamFormats { lines.append("    \(format)") }
        }
        lines.append("")
        lines.append("Components")
        for component in model.components {
            lines.append("  \(component.id.displayName): \(component.state.rawValue) \(component.version ?? "") \(component.location ?? "")")
            for note in component.notes where note.severity == .warning { lines.append("    ! \(note.text)") }
        }
        lines.append("")
        lines.append("Recent activity")
        for entry in model.activity.suffix(30) { lines.append("  \(entry.date.formatted(date: .omitted, time: .standard)) \(entry.message)") }
        return lines.joined(separator: "\n")
    }
}
