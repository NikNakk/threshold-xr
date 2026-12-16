import SwiftUI
import ThresholdCore

struct StackActivationView: View {
    private enum Stack: Hashable {
        case local(String)
        case release(String)
    }

    private enum Change: String, Identifiable {
        case activate, restore
        var id: Self { self }
    }

    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var stack: Stack?
    @State private var composition: URL?
    @State private var confirm: Change?

    var body: some View {
        @Bindable var model = model
        VStack(alignment: .leading, spacing: 16) {
            Text("Stack Activation").font(.title2.bold())
            Form {
                Section("Activate a stack") {
                    Picker("Stack", selection: $stack) {
                        Text("Choose an installed stack").tag(nil as Stack?)
                        ForEach(model.localPackages?.stacks.filter(\.available) ?? []) { build in
                            Text("\(build.label ?? "Shared build") (\(build.id.prefix(12)))")
                                .tag(Stack.local(build.id) as Stack?)
                        }
                        ForEach(model.installedReleaseStacks) { release in
                            Text(release.id).tag(Stack.release(release.id) as Stack?)
                        }
                    }
                    if model.showDeveloperOptions {
                        DisclosureGroup("Manual Windows Plugin Setup") {
                            LabeledContent("NotProton composition") {
                                HStack {
                                    Button(composition?.lastPathComponent ?? "Choose Folder…", action: chooseComposition)
                                    if composition != nil {
                                        Button("Clear") { composition = nil }
                                    }
                                }
                            }
                        }
                    }
                    Button("Activate Stack…") { confirm = .activate }
                        .disabled(stack == nil || model.stackActivationStatus?.needsRecovery == true)
                }
                if let status = model.stackActivationStatus {
                    if status.active != nil || status.canRollBack {
                        Section("Activation history") {
                            if let active = status.active {
                                LabeledContent("Last activated stack", value: SetupChecklist.friendlyStackName(active.stackID))
                                LabeledContent("Monado build", value: active.buildTag)
                            }
                            if status.canRollBack {
                                Button(status.needsRecovery ? "Recover Interrupted Switch…" : "Roll Back…") { confirm = .restore }
                            }
                        }
                    }
                }
            }
            .formStyle(.grouped)
            .disabled(model.busyAction != nil || model.isManagingPackages)
            HStack {
                if model.isSwitchingStack {
                    ProgressView().controlSize(.small)
                    Text(model.busyAction?.rawValue ?? "")
                }
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction).disabled(model.isSwitchingStack)
            }
        }
        .padding(20)
        .frame(minWidth: 570, minHeight: 365)
        .interactiveDismissDisabled(model.isSwitchingStack)
        .task {
            model.refreshStackActivation()
            if let selected = model.localPackages?.selected { stack = .local(selected) }
        }
        .alert(item: $model.stackActivationError) { error in
            Alert(title: Text(error.title), message: Text(error.message), dismissButton: .default(Text("OK")))
        }
        .confirmationDialog("Switch the Monado service?", isPresented: Binding(
            get: { confirm != nil }, set: { if !$0 { confirm = nil } }
        ), presenting: confirm) { change in
            Button(change == .activate ? "Activate Stack" : "Restore Configuration", role: .destructive) {
                run(change)
            }
        } message: { change in
            if change == .activate {
                if case .release = stack, composition == nil {
                    Text("This switches Monado and the shared native selection. If Windows integration is enabled and configured, its plugin switches with the stack. Running XR sessions will be interrupted.")
                } else {
                    Text(composition == nil
                     ? "This replaces the Monado LaunchAgents and the shared native selection. The Windows plugin is left as it is. Running XR sessions will be interrupted."
                     : "This replaces the Monado LaunchAgents, the shared native selection and the Threshold XR NotProton plugin. Running XR sessions will be interrupted.")
                }
            } else {
                Text("This restores the saved Monado LaunchAgents, shared selection and NotProton plugin. Running XR sessions will be interrupted.")
            }
        }
    }

    private func chooseComposition() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.message = "Choose the prepared folder containing threshold-notproton.json."
        if panel.runModal() == .OK { composition = panel.url }
    }

    private func run(_ change: Change) {
        switch change {
        case .activate:
            guard let stack else { return }
            Task {
                switch stack {
                case let .local(id):
                    await model.activateStack(localID: id, release: nil, composition: composition)
                case let .release(id):
                    let release = model.installedReleaseStacks.first { $0.id == id }
                    await model.activateStack(localID: nil, release: release, composition: composition)
                }
            }
        case .restore:
            Task { await model.rollBackStack() }
        }
    }
}
