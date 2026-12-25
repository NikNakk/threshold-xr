import AppKit
import SwiftUI
import ThresholdCore

/// First-run setup (design §5.9): each step shows what was found and the one action that fixes it.
struct SetupAssistantView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var confirmInstall: PublishedStack?
    @State private var showComposer = false
    @State private var copiedRosettaCommand = false
    @State private var eyeHeight = ""

    var body: some View {
        @Bindable var model = model
        let checklist = model.setupChecklist
        VStack(alignment: .leading, spacing: 14) {
            Text("Set Up Threshold XR").font(.title2.bold())
            Text("Threshold XR installs what your headset needs and checks that it all works together. Each step shows what to do next.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Form {
                Section {
                    ForEach(checklist.steps.filter { !Self.windowsSteps.contains($0.id) }) { step in
                        row(step)
                    }
                }
                Section {
                    Toggle("I want to play Windows VR games from Steam", isOn: $model.wantsWindowsGames)
                    ForEach(checklist.steps.filter { Self.windowsSteps.contains($0.id) }) { step in
                        row(step)
                    }
                    if let message = model.lastWindowsPluginMessage {
                        Label(message, systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                            .font(.callout)
                    }
                } footer: {
                    if !model.wantsWindowsGames {
                        Text("You don't need this for Mac or Quest apps.")
                            .foregroundStyle(.secondary)
                    } else if checklist[.windowsPlugin]?.state.isDone == true {
                        Text("Next, restart Steam. For each VR game, open Properties → Compatibility and choose NotProton, then turn on OpenXR (Threshold XR) under Developer.")
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .formStyle(.grouped)
            .disabled(model.isSwitchingStack)
            HStack {
                if model.isSwitchingStack {
                    ProgressView().controlSize(.small)
                    Text(model.busyAction?.rawValue ?? "")
                } else if model.isCheckingRecommendedStack {
                    ProgressView().controlSize(.small)
                    Text("Checking for new components…")
                }
                Spacer()
                Button("Check Again") { Task { await model.refreshSetup() } }
                    .disabled(model.isSwitchingStack || model.isCheckingRecommendedStack)
                Button(checklist.needsAttention ? "Not Now" : "Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(model.isSwitchingStack)
            }
        }
        .padding(20)
        .frame(width: Self.panelSize.width, height: Self.panelSize.height)
        .background(.background)
        .interactiveDismissDisabled(model.isSwitchingStack)
        .task { await model.refreshSetup() }
        .sheet(isPresented: $showComposer, onDismiss: { Task { await model.refreshSetup() } }) {
            NotProtonCompositionView(context: model.context).environment(model)
        }
        .alert(item: $model.stackActivationError) { error in
            Alert(title: Text(error.title), message: Text(error.message), dismissButton: .default(Text("OK")))
        }
        .confirmationDialog("Install \(confirmInstall.map { SetupChecklist.friendlyStackName($0.id) } ?? "")?", isPresented: Binding(
            get: { confirmInstall != nil }, set: { if !$0 { confirmInstall = nil } }
        ), presenting: confirmInstall) { stack in
            Button("Install") { Task { await model.installAndActivate(stack) } }
        } message: { _ in
            Text("Threshold XR downloads the components, checks them and starts using them. Close any VR games first, because this interrupts them. You can go back later from Components.")
        }
    }

    /// A sensible standing eye height, with either decimal separator.
    private var typedEyeHeight: Double? {
        Double(eyeHeight.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: "."))
            .flatMap { (0.5...2.5).contains($0) ? $0 : nil }
    }

    private func saveEyeHeight() {
        guard let height = typedEyeHeight, model.monado?.isServiceRunning != true else { return }
        Task { _ = await model.saveMonadoSettings(["monado.floorEyeHeight": .decimal(height)], reload: true) }
    }

    static let panelSize = CGSize(width: 620, height: 790)

    private static let windowsSteps: Set<SetupChecklist.StepID> = [.rosetta, .developerTools, .windowsTools, .windowsPlugin]

    @ViewBuilder private func row(_ step: SetupChecklist.Step) -> some View {
        HStack(alignment: .top, spacing: 10) {
            symbol(step.state)
                .frame(width: 18)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 3) {
                Text(step.title).font(.headline)
                Text(step.state.detail)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            Spacer(minLength: 8)
            action(step)
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder private func symbol(_ state: SetupChecklist.State) -> some View {
        switch state {
        case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .needsAction: Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.orange)
        case .waiting: Image(systemName: "circle.dotted").foregroundStyle(.secondary)
        case .optional: Image(systemName: "info.circle").foregroundStyle(.secondary)
        case .checking: ProgressView().controlSize(.small)
        }
    }

    @ViewBuilder private func action(_ step: SetupChecklist.Step) -> some View {
        switch (step.id, step.state) {
        case (.stack, .needsAction):
            if let stack = model.recommendedStack?.stack {
                Button("Install…") { confirmInstall = stack }
                    .buttonStyle(.borderedProminent)
            } else if !model.followExperimentalStacks, model.recommendedStack?.error == nil {
                Button("Use Experimental") { model.followExperimentalStacks = true }
                    .buttonStyle(.borderedProminent)
            }
        case (.stack, .done):
            if let stack = model.recommendedStack?.stack, let active = model.stackActivationStatus?.active?.stackID,
               SetupChecklist.offer(stack.id, active: active) == .update {
                Button("Update…") { confirmInstall = stack }
                    .help("Install \(SetupChecklist.friendlyStackName(stack.id)), which is newer than the components you use now.")
            }
        case (.service, .needsAction):
            if model.monado?.serviceState == .notLoaded {
                Button("Turn On") { model.perform(.load) }.disabled(model.busyAction != nil)
            }
        case (.registration, .needsAction):
            if model.monado?.installation.runtimeManifest != nil {
                Button("Use Threshold XR") {
                    Task {
                        await model.registerSystemRuntime(systemWide: false)
                        await model.refreshSetup()
                    }
                }
                .disabled(model.isRegisteringSystemRuntime)
            }
        case (.eyeHeight, .optional):
            HStack(spacing: 6) {
                TextField("Eye height", text: $eyeHeight, prompt: Text(verbatim: 1.6.formatted(.number.precision(.fractionLength(2)))))
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .multilineTextAlignment(.trailing)
                    .frame(width: 60)
                    .onSubmit(saveEyeHeight)
                Text("m").foregroundStyle(.secondary)
                Button("Save", action: saveEyeHeight)
                    .disabled(typedEyeHeight == nil || model.busyAction != nil || model.monado?.isServiceRunning == true)
                    .help(model.monado?.isServiceRunning == true ? "Close any VR games first." : "Saves your eye height for every game.")
            }
        case (.rosetta, .needsAction), (.rosetta, .optional):
            VStack(alignment: .trailing, spacing: 4) {
                Button(copiedRosettaCommand ? "Copied Command" : "Copy Install Command") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString("softwareupdate --install-rosetta --agree-to-license", forType: .string)
                    copiedRosettaCommand = true
                }
                .help("Copies `softwareupdate --install-rosetta --agree-to-license` to run in Terminal.")
                Link("Apple Instructions", destination: URL(string: "https://support.apple.com/en-us/102527")!)
                    .font(.caption)
            }
        case (.developerTools, .needsAction), (.developerTools, .optional):
            Button("Install…") { Task { await DeveloperTools.requestInstall() } }
                .help("Opens Apple's installer. When it finishes, choose Check Again.")
        case (.windowsTools, .needsAction):
            VStack(alignment: .trailing, spacing: 4) {
                if model.windowsRequirements?.crossOverFound == false {
                    Link("Get CrossOver", destination: URL(string: "https://www.codeweavers.com/store/")!)
                }
                if let windows = model.windowsRequirements, !windows.notProtonConfigured || model.notProtonIsTooOld {
                    Link(windows.notProtonConfigured ? "Update NotProton" : "Get NotProton", destination: URL(string: "https://github.com/NotProtonNot/NotProton/releases")!)
                }
            }
        case (.windowsPlugin, .needsAction):
            VStack(alignment: .trailing, spacing: 4) {
                if !model.installedReleaseStacks.isEmpty {
                    Button(model.windowsPluginInstalled ? "Update Plugin" : "Install Plugin") {
                        Task { await model.installWindowsPluginForActiveStack() }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.isSwitchingStack)
                }
                if model.showDeveloperOptions || model.installedReleaseStacks.isEmpty {
                    Button("Customize…") { showComposer = true }
                        .controlSize(.small)
                }
            }
        default:
            EmptyView()
        }
    }
}
