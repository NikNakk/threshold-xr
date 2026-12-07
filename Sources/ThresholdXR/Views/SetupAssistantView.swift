import AppKit
import SwiftUI
import ThresholdCore

/// First-run setup (design §5.9): each step shows what was found and the one action that fixes it.
struct SetupAssistantView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var confirmInstall: PublishedStack?
    @State private var showComposer = false

    var body: some View {
        @Bindable var model = model
        let checklist = model.setupChecklist
        VStack(alignment: .leading, spacing: 14) {
            Text("Set Up Threshold XR").font(.title2.bold())
            Text("Threshold XR installs a tested set of components and checks everything OpenXR applications need. Each step shows the one thing to do next.")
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
                } footer: {
                    if !model.wantsWindowsGames {
                        Text("Native and Quest applications need none of the Windows steps.")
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
                    Text("Checking for the recommended stack…")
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
            NotProtonCompositionView(context: model.context)
        }
        .alert(item: $model.stackActivationError) { error in
            Alert(title: Text(error.title), message: Text(error.message), dismissButton: .default(Text("OK")))
        }
        .confirmationDialog("Install and activate \(confirmInstall?.id ?? "")?", isPresented: Binding(
            get: { confirmInstall != nil }, set: { if !$0 { confirmInstall = nil } }
        ), presenting: confirmInstall) { stack in
            Button("Install and Activate") { Task { await model.installAndActivate(stack) } }
        } message: { _ in
            Text("Threshold XR downloads and verifies every component, then switches Monado to this stack. Running XR sessions will be interrupted. You can go back with Components → More → Roll Back or Switch Stack.")
        }
    }

    static let panelSize = CGSize(width: 620, height: 700)

    private static let windowsSteps: Set<SetupChecklist.StepID> = [.rosetta, .windowsTools, .windowsPlugin]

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
            }
        case (.stack, .done):
            if let stack = model.recommendedStack?.stack, stack.id != model.stackActivationStatus?.active?.stackID {
                Button("Switch…") { confirmInstall = stack }
                    .help("Install and activate \(stack.id) instead of the current stack.")
            }
        case (.service, .needsAction):
            if model.monado?.serviceState == .notLoaded {
                Button("Load") { model.perform(.load) }.disabled(model.busyAction != nil)
            }
        case (.rosetta, .needsAction), (.rosetta, .optional):
            Link("Instructions", destination: URL(string: "https://support.apple.com/en-us/102527")!)
        case (.windowsTools, .needsAction):
            VStack(alignment: .trailing, spacing: 4) {
                if model.windowsRequirements?.crossOverFound == false {
                    Link("Get CrossOver", destination: URL(string: "https://www.codeweavers.com/store/")!)
                }
                if model.windowsRequirements?.notProtonConfigured == false {
                    Link("Get NotProton", destination: URL(string: "https://github.com/NotProtonNot/NotProton/releases")!)
                }
            }
        case (.windowsPlugin, .needsAction):
            Button("Compose Plugin…") { showComposer = true }
        default:
            EmptyView()
        }
    }
}
