import SwiftUI
import ThresholdCore

struct HomeView: View {
    @Environment(AppModel.self) private var model
    @Binding var selection: SidebarItem
    @State private var confirmStop = false
    @State private var confirmStart = false
    @State private var confirmSystemRuntime = false
    @State private var showTechnicalDetails = false
    @State private var initializedDetails = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                if let status = model.monado {
                    readinessCard(status)
                    if let update = model.availableUpdate { UpdateCard(stack: update) }
                    if let report = status.lastRun, report.hasProblems {
                        LastRunProblems(report: report, logPath: status.installation.agent?.standardErrorPath) {
                            selection = .diagnostics
                        }
                    }
                    ThresholdHomePanel()
                    modes(status)
                    DisclosureGroup("Runtime & Service Details", isExpanded: $showTechnicalDetails) {
                        VStack(alignment: .leading, spacing: 16) {
                            statusGrid(status)
                            serviceControls(status)
                            registration(status)
                        }
                        .padding(.top, 10)
                    }
                    .font(.headline)
                    .onAppear {
                        if !initializedDetails {
                            initializedDetails = true
                            showTechnicalDetails = model.showDeveloperOptions
                                || !status.installation.isInstalled
                                || !status.isSessionRuntime
                                || status.lastRun?.hasProblems == true
                        }
                    }
                } else {
                    ProgressView("Checking Monado…")
                        .frame(maxWidth: .infinity, minHeight: 200)
                }
            }
            .padding(24)
            .frame(maxWidth: 960, alignment: .leading)
        }
    }

    // MARK: Readiness Hero

    private func readinessCard(_ status: MonadoStatus) -> some View {
        let checklist = model.setupChecklist
        let ready = !checklist.needsAttention && status.installation.isInstalled
        let activeStack = model.stackActivationStatus?.active?.stackID
        return HStack(alignment: .top, spacing: 14) {
            Image(systemName: ready ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                .font(.system(size: 32))
                .foregroundStyle(ready ? .green : .orange)
            VStack(alignment: .leading, spacing: 6) {
                Text(ready ? "Ready to Play" : "Setup Needed")
                    .font(.title2.weight(.semibold))
                Text(readinessSummary(status: status, ready: ready, activeStack: activeStack))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    StatusPill(text: status.headsetSummary.0, tone: status.headsetSummary.2)
                    if let activeStack {
                        StatusPill(text: SetupChecklist.friendlyStackName(activeStack), tone: .neutral)
                    }
                    if model.wantsWindowsGames || model.windowsPluginInstalled {
                        let pluginReady = checklist[.windowsPlugin]?.state.isDone ?? model.windowsPluginInstalled
                        StatusPill(text: pluginReady ? "Windows Steam Ready" : "Windows Plugin Needs Update",
                                   tone: pluginReady ? .good : .caution)
                    }
                }
                .padding(.top, 2)
                HStack(spacing: 10) {
                    if !ready {
                        Button("Set Up Threshold XR…", systemImage: "checklist") {
                            model.showSetupAssistant = true
                        }
                        .buttonStyle(.borderedProminent)
                    } else {
                        Button("Applications", systemImage: "square.grid.2x2") {
                            selection = .applications
                        }
                        .buttonStyle(.borderedProminent)
                        Button("VR Catalogue", systemImage: "books.vertical") {
                            selection = .vrCatalogue
                        }
                    }
                }
                .padding(.top, 4)
            }
            Spacer(minLength: 0)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(ready ? Color.secondary.opacity(0.25) : Color.orange.opacity(0.6)))
    }

    private func readinessSummary(status: MonadoStatus, ready: Bool, activeStack: String?) -> String {
        if !ready {
            let pending = model.setupChecklist.steps.filter { step in
                step.required && !step.state.isDone
            }.map(\.title)
            if !pending.isEmpty {
                return "Finish \(pending.joined(separator: ", ")) in Set Up Threshold XR to start playing."
            }
            return "Finish setup to install and configure your OpenXR runtime."
        }
        if status.headsetModel == .wireless, [.notDetected, .lookingOverWiFi].contains(status.headsetState) {
            return "Everything is configured. Launch any VR game and open ALVR on your headset — Monado starts automatically."
        }
        if status.headsetState == .notDetected {
            return "Everything is configured. Connect your \(status.headsetModel.name) when you are ready and launch any VR game — Monado starts automatically."
        }
        return "Your \(status.headsetModel.name) and OpenXR runtime are ready. Launch Threshold Home or start a VR game directly from Applications or Steam."
    }

    // MARK: Status

    private func statusGrid(_ status: MonadoStatus) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Monado runtime").font(.title2.weight(.semibold))
            Grid(horizontalSpacing: 12, verticalSpacing: 12) {
                GridRow {
                    StatusCard(title: "Installation", systemImage: "externaldrive", summary: status.installSummary)
                    StatusCard(title: "Service", systemImage: "gearshape.2", summary: status.serviceSummary)
                }
                GridRow {
                    StatusCard(title: "Runtime", systemImage: "dot.radiowaves.left.and.right", summary: status.runtimeSummary)
                    StatusCard(title: "Headset", systemImage: "visionpro", summary: status.headsetSummary)
                }
            }
            Text("Checked \(status.checkedAt.formatted(date: .omitted, time: .standard))")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: Controls

    @ViewBuilder
    private func serviceControls(_ status: MonadoStatus) -> some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 10) {
                    switch status.serviceState {
                    case .notLoaded:
                        Button("Load LaunchAgent") { model.perform(.load) }
                            .help("Register the existing LaunchAgent with launchd (launchctl bootstrap).")
                    case .notRegistered:
                        Text("Install Monado's LaunchAgent with monado-service-xpc-control install.")
                            .foregroundStyle(.secondary)
                    default:
                        Button {
                            confirmStart = true
                        } label: {
                            Label("Start", systemImage: "play.fill")
                        }
                        .disabled(status.isServiceRunning || !status.installation.isInstalled)

                        Button {
                            if (status.connectedClientEstimate ?? 0) > 0 { confirmStop = true } else { model.perform(.stop) }
                        } label: {
                            Label("Stop", systemImage: "stop.fill")
                        }
                        .disabled(!status.isServiceRunning)

                        Button {
                            model.perform(.restart)
                        } label: {
                            Label("Restart", systemImage: "arrow.clockwise")
                        }
                        .disabled(!status.isServiceRunning)
                        .help("Stop the running service and start it again (launchctl kickstart -k).")

                        if model.offerForceStop && status.isServiceRunning {
                            Button("Force Stop", role: .destructive) { model.perform(.forceStop) }
                                .help("Send SIGKILL. Use only if Monado does not respond to Stop.")
                        }
                    }

                    Spacer()

                    if let action = model.busyAction {
                        ProgressView().controlSize(.small)
                        Text("\(action.rawValue)…").foregroundStyle(.secondary)
                    }
                }
                .disabled(model.busyAction != nil)

                Text(lifecycleNote(status))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if !status.pendingEnvironmentChanges.isEmpty {
                    Label("Saved settings are waiting for the VR service to reload.", systemImage: "exclamationmark.arrow.triangle.2.circlepath")
                        .foregroundStyle(.orange)
                        .onTapGesture { selection = .headset }
                }
            }
            .padding(6)
        } label: {
            Text("Service").font(.headline)
        }
        .confirmationDialog("Start Monado without an application?", isPresented: $confirmStart) {
            Button("Start Monado") { model.perform(.start) }
        } message: {
            Text("A manually started service claims the headset and keeps running until you stop it, even with no applications connected. Applications normally start Monado automatically when they need it.")
        }
        .confirmationDialog("Stop Monado?", isPresented: $confirmStop) {
            Button("Stop Monado", role: .destructive) { model.perform(.stop) }
        } message: {
            Text("\(status.connectedClientEstimate ?? 0) connection(s) are open. Running XR applications will lose the runtime.")
        }
    }

    private func lifecycleNote(_ status: MonadoStatus) -> String {
        let idle = status.installation.agent?.environment["IPC_EXIT_WHEN_IDLE"] == "1"
        var note = "Monado runs under launchd, independently of Threshold XR. Quitting this app leaves it running."
        if idle {
            let delay = status.installation.agent?.environment["IPC_EXIT_WHEN_IDLE_DELAY_MS"] ?? "5000"
            note += " It exits \(delay) ms after the last application disconnects."
        }
        return note
    }

    // MARK: Registration

    private func registration(_ status: MonadoStatus) -> some View {
        let active = status.registration.activeRuntime
        let managed = SystemRuntimeRegistration.isManaged(status.registration, context: model.context)
        return GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                LabeledContent("System runtime") {
                    if status.isSystemRuntime {
                        StatusPill(text: "Threshold XR's Monado", tone: .good)
                    } else if let name = active?.manifest?.name {
                        StatusPill(text: name.localizedCaseInsensitiveContains("monado") ? "Another Monado build" : name, tone: .caution)
                    } else {
                        StatusPill(text: "None registered", tone: .caution)
                    }
                }
                if let active {
                    LabeledContent("Active runtime file") { PathText(path: active.url.path) }
                    if !status.isSystemRuntime, let library = active.manifest?.libraryURL {
                        LabeledContent("Loads") { PathText(path: library.path) }
                    }
                }
                LabeledContent("Login session override") {
                    if let override = status.registration.sessionOverride {
                        PathText(path: override)
                    } else {
                        Text("None").foregroundStyle(.secondary)
                    }
                }
                Text(registrationNote(status, managed: managed))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if !status.isSystemRuntime, status.installation.runtimeManifest != nil {
                    HStack {
                        Button("Use Threshold XR's Monado for All Apps…") { confirmSystemRuntime = true }
                            .disabled(model.isRegisteringSystemRuntime)
                        if model.isRegisteringSystemRuntime { ProgressView().controlSize(.small) }
                    }
                }
            }
            .padding(6)
        } label: {
            Text("OpenXR registration").font(.headline)
        }
        .confirmationDialog("Use Threshold XR's Monado for all apps?", isPresented: $confirmSystemRuntime) {
            Button("Use for My Account") { Task { await model.registerSystemRuntime(systemWide: false) } }
            Button("Use System-Wide…") { Task { await model.registerSystemRuntime(systemWide: true) } }
        } message: {
            Text("Applications started from Finder, the Dock or a terminal will use the Monado from your active stack, and follow it when you change stacks.\n\nFor your account, Threshold XR links active_runtime.json in \(SystemRuntimeRegistration.userDirectory(context: model.context).path), which OpenXR apps check first. No password is needed.\n\nSystem-wide, it links the file in \(SystemRuntimeRegistration.systemDirectory(status.registration).path) instead, and macOS asks for an administrator password. Only programs that ignore your account's settings need it.\n\nExisting files are kept with “\(SystemRuntimeRegistration.backupSuffix)” added to their names.")
        }
        .alert(item: Bindable(model).systemRuntimeError) { error in
            Alert(title: Text(error.title), message: Text(error.message), dismissButton: .default(Text("OK")))
        }
    }

    private func registrationNote(_ status: MonadoStatus, managed: Bool) -> String {
        if managed && status.isSystemRuntime {
            return "Applications started from Finder, the Dock or a terminal use the same Monado as Threshold XR, and follow it when you change stacks."
        }
        if status.isSystemRuntime {
            return "Applications started from Finder, the Dock or a terminal find this Monado through the standard loader."
        }
        if status.isSessionRuntime {
            return "Applications in this login session use Threshold XR's Monado through the login session override. Anything that does not inherit it, such as a program started over SSH or by another user, loads the system runtime above instead."
        }
        return "Applications load the system runtime above, which is not the Monado Threshold XR runs."
    }

    // MARK: Modes

    private func modes(_ status: MonadoStatus) -> some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 12) {
                ModeRow(
                    title: "Runtime only",
                    systemImage: "cpu",
                    detail: "Monado serves OpenXR applications started any way you like. Nothing else is required."
                ) {
                    StatusPill(text: status.isSessionRuntime ? "Available" : "Runtime not selected", tone: status.isSessionRuntime ? .good : .caution)
                }
                Divider()
                ModeRow(
                    title: "Threshold Home",
                    systemImage: "house.lodge",
                    detail: "The immersive home in the headset. It launches applications and returns when they exit."
                ) {
                    StatusPill(text: model.homeStatus == nil ? "Not running" : "Running", tone: model.homeStatus == nil ? .inactive : .good)
                }
                Divider()
                ModeRow(
                    title: "Direct launch",
                    systemImage: "arrow.up.forward.app",
                    detail: "Start one application straight into the headset, without the home environment."
                ) {
                    Button("Applications") { selection = .applications }
                }
            }
            .padding(6)
        } label: {
            Text("Ways to use Threshold").font(.headline)
        }
    }
}

/// Problems from Monado's most recent run, so a failed start is visible
/// even after the service has exited again.
private struct LastRunProblems: View {
    @Environment(AppModel.self) private var model
    let report: MonadoRunReport
    let logPath: String?
    let showDiagnostics: () -> Void
    @State private var showAll = false

    var body: some View {
        let shown = showAll ? report.problems : Array(report.problems.prefix(2))
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.title2)
                .foregroundStyle(.orange)
                .frame(width: 30)
            VStack(alignment: .leading, spacing: 6) {
                Text("Monado's last run had problems").font(.headline)
                ForEach(shown, id: \.self) { problem in
                    VStack(alignment: .leading, spacing: 1) {
                        Text(problem.summary)
                        Text(problem.logLine)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                            .help(problem.logLine)
                    }
                }
                Text(caption).font(.caption).foregroundStyle(.secondary)
                HStack(spacing: 12) {
                    if report.problems.count > 2 {
                        Button(showAll ? "Show fewer" : "Show all \(report.problems.count)") { showAll.toggle() }
                            .buttonStyle(.link)
                    }
                    Button("Service log", action: showDiagnostics).buttonStyle(.link)
                    if let logPath {
                        Button("Open in Console") { model.open(logPath) }.buttonStyle(.link)
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.orange.opacity(0.6)))
    }

    private var caption: String {
        var parts: [String] = []
        if let tag = report.buildTag { parts.append("Build \(tag)") }
        if let modified = report.logModified {
            parts.append("log written \(modified.formatted(.relative(presentation: .named)))")
        }
        return parts.joined(separator: " · ")
    }
}

private struct StatusCard: View {
    let title: String
    let systemImage: String
    let summary: (String, String, Tone)

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: systemImage)
                .font(.title2)
                .foregroundStyle(summary.2.color)
                .frame(width: 30)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.subheadline).foregroundStyle(.secondary)
                Text(summary.0).font(.title3.weight(.semibold))
                Text(summary.1)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(14)
        .frame(maxWidth: .infinity, minHeight: 96, alignment: .topLeading)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.separator))
        .accessibilityElement(children: .combine)
    }
}

private struct ModeRow<Accessory: View>: View {
    let title: String
    let systemImage: String
    let detail: String
    @ViewBuilder let accessory: Accessory

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: systemImage).frame(width: 24).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.headline)
                Text(detail).font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            accessory
        }
    }
}

/// Offers the newer VR components on the followed channel. It is not a problem, so Home stays ready to play.
private struct UpdateCard: View {
    @Environment(AppModel.self) private var model
    let stack: PublishedStack
    @State private var confirmInstall = false

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: "arrow.down.circle.fill")
                .font(.system(size: 24))
                .foregroundStyle(.tint)
            VStack(alignment: .leading, spacing: 3) {
                Text(stack.channel == .experimental ? "Experimental update available" : "Update available").font(.headline)
                Text("Newer VR components: \(SetupChecklist.friendlyStackName(stack.id)).")
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            if model.busyAction == .installStack {
                ProgressView().controlSize(.small)
                Text("Updating…").foregroundStyle(.secondary)
            } else {
                Button("Update…") { confirmInstall = true }
                    .disabled(model.busyAction != nil || model.isInstallingRelease)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.secondary.opacity(0.25)))
        .confirmationDialog("Update to \(SetupChecklist.friendlyStackName(stack.id))?", isPresented: $confirmInstall) {
            Button("Update") { Task { await model.installAndActivate(stack) } }
        } message: {
            Text("Threshold XR downloads the components, checks them and starts using them. Close any VR games first, because this interrupts them. You can go back later from Components.")
        }
        .alert(item: Binding(get: { model.showSetupAssistant ? nil : model.stackActivationError },
                             set: { model.stackActivationError = $0 })) { error in
            Alert(title: Text(error.title), message: Text(error.message), dismissButton: .default(Text("OK")))
        }
    }
}
