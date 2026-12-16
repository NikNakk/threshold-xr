import SwiftUI
import ThresholdCore
import UniformTypeIdentifiers

struct ComponentsView: View {
    @Environment(AppModel.self) private var model
    @State private var selection: ComponentID? = .monado
    @State private var showGitHubBuilds = false
    @State private var showSteamBridgeBuild = false
    @State private var showLocalBuilds = false
    @State private var showLocalBuildOverrides = false
    @State private var showStackActivation = false

    var body: some View {
        VStack(spacing: 0) {
            actionBar
            HSplitView {
                List(model.components, selection: $selection) { component in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(component.id.displayName).font(.headline)
                            Text(component.id.role.rawValue).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        StatusPill(text: component.state.rawValue, tone: component.state.tone)
                    }
                    .padding(.vertical, 3)
                    .tag(component.id)
                }
                .frame(minWidth: 240, idealWidth: 280, maxWidth: 360)
                .overlay {
                    if model.components.isEmpty && model.isDiscoveringComponents {
                        ProgressView("Detecting components…")
                    }
                }

                Group {
                    if let id = selection, let component = model.components.first(where: { $0.id == id }) {
                        ComponentDetail(component: component)
                            .id(component.id)
                    } else {
                        Text("Select a component").foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
                .frame(minWidth: 420, maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .sheet(isPresented: $showStackActivation) { StackActivationView().environment(model) }
        .confirmationDialog("Activate \(model.stackToActivate?.id ?? "")?", isPresented: Binding(
            get: { model.stackToActivate != nil }, set: { if !$0 { model.stackToActivate = nil } }
        ), presenting: model.stackToActivate) { stack in
            Button("Activate Stack") {
                Task { await model.activateStack(localID: nil, release: stack, composition: nil) }
            }
            Button("Not Now", role: .cancel) {}
        } message: { _ in
            Text("This switches Monado and the shared native selection. If Windows integration is enabled and configured, its plugin switches with the stack. Running XR sessions will be interrupted. You can go back with More → Roll Back or Switch Stack.")
        }
        // The stack sheet shows its own errors while it is open.
        .alert(item: Binding(
            get: { showStackActivation || showLocalBuildOverrides || showGitHubBuilds ? nil : model.stackActivationError },
            set: { model.stackActivationError = $0 }
        )) { error in
            Alert(title: Text(error.title), message: Text(error.message), dismissButton: .default(Text("OK")))
        }
        .sheet(isPresented: $showLocalBuildOverrides) { LocalBuildOverridesView().environment(model) }
        .sheet(isPresented: $showLocalBuilds) { LocalBuildsView().environment(model) }
        .sheet(isPresented: $showGitHubBuilds) { GitHubBuildsView().environment(model) }
        .sheet(isPresented: $showSteamBridgeBuild) { WineSetupView().environment(model) }
        .task { await model.refreshReleaseStacks() }
    }

    private var actionBar: some View {
        StackHeader(
            showStackActivation: $showStackActivation, showGitHubBuilds: $showGitHubBuilds,
            showLocalBuilds: $showLocalBuilds, showSteamBridgeBuild: $showSteamBridgeBuild,
            showLocalBuildOverrides: $showLocalBuildOverrides)
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.bar)
            .overlay(alignment: .bottom) { Divider() }
    }
}

/// The stack this Mac runs, the newest published one on the followed channel, and the one
/// button that installs it. Everything else lives in the More and Developer menus.
private struct StackHeader: View {
    @Environment(AppModel.self) private var model
    @Binding var showStackActivation: Bool
    @Binding var showGitHubBuilds: Bool
    @Binding var showLocalBuilds: Bool
    @Binding var showSteamBridgeBuild: Bool
    @Binding var showLocalBuildOverrides: Bool
    @State private var confirmInstall: PublishedStack?
    @State private var confirmReset = false

    private var activeID: String? { model.stackActivationStatus?.active?.stackID }
    private var channel: PublishedStack.Channel { model.followExperimentalStacks ? .experimental : .stable }
    private var available: PublishedStack? {
        guard let stack = model.recommendedStack?.stack, stack.channel == channel else { return nil }
        return stack
    }
    private var busy: Bool {
        model.busyAction != nil || model.isInstallingRelease || model.buildCatalogue.installing != nil
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 16) { summary; Spacer(minLength: 12); controls }
            VStack(alignment: .leading, spacing: 10) { summary; controls }
        }
        .task { await model.checkRecommendedStack() }
        .confirmationDialog("Reset Shared Launch Selection?", isPresented: $confirmReset) {
            Button("Reset Selection", role: .destructive) { Task { await model.clearLaunchStack() } }
        } message: {
            Text("Future launches will use app-profile defaults. This clears shared native overrides and any prepared Windows XR profile. Installed builds, the Monado service and the NotProton plugin stay in place.")
        }
        .confirmationDialog("Install and activate \(confirmInstall?.id ?? "")?", isPresented: Binding(
            get: { confirmInstall != nil }, set: { if !$0 { confirmInstall = nil } }
        ), presenting: confirmInstall) { stack in
            Button("Install and Activate") { Task { await model.installAndActivate(stack) } }
        } message: { _ in
            Text("Threshold XR downloads and verifies every component, then switches Monado to this stack. Running XR sessions will be interrupted. You can go back with More → Roll Back or Switch Stack.")
        }
    }

    private var summary: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("Release stack").font(.caption).foregroundStyle(.secondary)
            Text(activeID.map(SetupChecklist.friendlyStackName) ?? "No release stack installed")
                .font(.title3.weight(.semibold))
                .textSelection(.enabled)
                .help(activeID ?? "No release stack installed")
            if activeID?.hasPrefix("trial-") == true {
                Button("Temporary stack • Roll Back…") { showStackActivation = true }
                    .buttonStyle(.link).disabled(busy)
            }
            if let overrides = model.localBuildOverrides, !overrides.paths.isEmpty || !overrides.windows.isEmpty {
                Button {
                    showLocalBuildOverrides = true
                } label: {
                    Label("\(overrides.paths.count + overrides.windows.count) local build overrides", systemImage: "hammer")
                }
                .buttonStyle(.link)
                .disabled(busy)
            }
            HStack(spacing: 6) {
                if model.isCheckingRecommendedStack { ProgressView().controlSize(.mini) }
                Text(status).font(.callout).foregroundStyle(.secondary)
            }
        }
    }

    private var status: String {
        if model.busyAction == .installStack { return "Downloading and verifying components…" }
        if model.isCheckingRecommendedStack && available == nil { return "Checking for the newest \(channel.rawValue) stack…" }
        guard let stack = available else {
            if let error = model.recommendedStack?.error { return "Could not check for stacks: \(error)" }
            return channel == .stable
                ? "No stable stack has been published yet. Choose Experimental to try a preview."
                : "No experimental stack has been published yet."
        }
        if stack.id == activeID { return "Up to date with the newest \(channel.rawValue) stack." }
        if let active = model.recentStacks?.stacks.first(where: { $0.id == activeID }), let variant = active.variant {
            return "Running the \(variant) variant. \(stack.id) is the newest experimental stack."
        }
        let windows = stack.stack.windows != nil ? ", including Windows games support" : ""
        return "\(stack.id) is available: \(stack.stack.releases.count) components\(windows)."
    }

    private var controls: some View {
        HStack(spacing: 8) {
            Picker("Channel", selection: Binding(
                get: { model.followExperimentalStacks }, set: { model.followExperimentalStacks = $0 }
            )) {
                Text("Stable").tag(false)
                Text("Experimental").tag(true)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .help("Stable stacks are tested on a headset. Experimental stacks are built and checked automatically.")
            installButton
            if channel == .experimental { recentMenu }
            moreMenu
            if model.showDeveloperOptions { developerMenu }
        }
    }

    @ViewBuilder private var installButton: some View {
        if model.busyAction == .installStack {
            HStack(spacing: 6) { ProgressView().controlSize(.small); Text("Installing…") }
        } else if let stack = available, stack.id != activeID {
            Button(activeID == nil ? "Install Stack" : "Update Stack", systemImage: "arrow.down.circle") { confirmInstall = stack }
                .buttonStyle(.borderedProminent)
                .disabled(busy)
                .help("Download, verify and activate \(stack.id).")
        } else if available == nil && channel == .stable && !model.isCheckingRecommendedStack {
            Button("Try Experimental") { model.followExperimentalStacks = true }
                .buttonStyle(.borderedProminent)
                .disabled(busy)
                .help("Switch to the Experimental channel to install the latest preview stack.")
        }
    }

    /// Every recent experimental stack, variants such as `foveation` included, to install or go back to.
    @ViewBuilder private var recentMenu: some View {
        let recent = model.recentStacks?.stacks ?? []
        if !recent.isEmpty {
            Menu {
                ForEach(recent) { stack in
                    Button {
                        confirmInstall = stack
                    } label: {
                        if stack.id == activeID { Label(recentTitle(stack), systemImage: "checkmark") }
                        else { Text(recentTitle(stack)) }
                    }
                    .disabled(stack.id == activeID)
                }
                if let error = model.recentStacks?.error {
                    Divider()
                    Text(error)
                }
            } label: {
                Label("Recent", systemImage: "clock.arrow.circlepath")
            }
            .fixedSize()
            .disabled(busy)
            .help("Install one of the recent experimental stacks, including variants that are never installed automatically.")
        }
    }

    private func recentTitle(_ stack: PublishedStack) -> String {
        var title = stack.id
        if let variant = stack.variant { title += " (\(variant))" }
        if model.installedReleaseStacks.contains(where: { $0.id == stack.id }) { title += ", installed" }
        return title
    }

    private var moreMenu: some View {
        Menu {
            Button("Set Up Threshold XR…", systemImage: "checklist") { model.showSetupAssistant = true }
            Button("Roll Back or Switch Stack…", systemImage: "arrow.trianglehead.clockwise.rotate.90") {
                showStackActivation = true
            }
            .disabled(busy)
            if let stack = available {
                Button("Release Notes for \(stack.id)", systemImage: "doc.text") { NSWorkspace.shared.open(stack.page) }
            }
            Divider()
            Button("Check for New Stacks", systemImage: "arrow.triangle.2.circlepath") {
                Task { await model.checkRecommendedStack() }
            }
            .disabled(model.isCheckingRecommendedStack)
            Button("Detect Components Again", systemImage: "arrow.clockwise") {
                Task { await model.discoverComponents() }
            }
            .disabled(model.isDiscoveringComponents)
        } label: {
            Label("More", systemImage: "ellipsis.circle")
        }
        .fixedSize()
    }

    private var developerMenu: some View {
        Menu {
            Button("Local Build Overrides…", systemImage: "hammer") { showLocalBuildOverrides = true }
            Button("Component Releases…", systemImage: "arrow.down.circle") { showGitHubBuilds = true }
            Button("Install Stack from Manifest…", systemImage: "doc.badge.arrow.up") {
                let panel = NSOpenPanel()
                panel.allowedContentTypes = [.json]
                panel.message = "Choose a pinned Threshold XR release stack from a trusted source."
                if panel.runModal() == .OK, let url = panel.url {
                    Task { await model.installReleaseStack(url) }
                }
            }
            Button("Build Snapshots…", systemImage: "shippingbox.circle") { showLocalBuilds = true }
            Divider()
            advancedSetupMenu
        } label: {
            let updates = model.buildCatalogue.updateCount
            Label(updates > 0 ? "Developer (\(updates))" : "Developer", systemImage: "hammer")
        }
        .fixedSize()
        .disabled(busy || model.isManagingPackages)
        .help("Local overrides, component releases, stack manifests and build snapshots.")
    }

    private var advancedSetupMenu: some View {
        Menu("Advanced Setup", systemImage: "gearshape") {
            Button("Reset Shared Launch Selection…", systemImage: "arrow.counterclockwise") {
                confirmReset = true
            }
            Button("Standalone Wine and Legacy Steam…", systemImage: "shippingbox") { showSteamBridgeBuild = true }
        }
    }
}

private struct ComponentDetail: View {
    @Environment(AppModel.self) private var model
    let component: ComponentStatus
    @State private var overrideText = ""

    var body: some View {
        Form {
            Section {
                LabeledContent("Status") { StatusPill(text: component.state.rawValue, tone: component.state.tone) }
                LabeledContent("Role", value: component.id.role.rawValue)
                LabeledContent("Version", value: component.version ?? "Unknown")
                LabeledContent("Location") {
                    if let location = component.location { PathText(path: location) } else { Text("—").foregroundStyle(.secondary) }
                }
                if let source = component.source {
                    LabeledContent("Source checkout") {
                        VStack(alignment: .trailing, spacing: 2) {
                            Text(source.summary).font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                            PathText(path: source.root.path)
                        }
                    }
                }
            } header: {
                VStack(alignment: .leading, spacing: 4) {
                    Text(component.id.displayName).font(.title2.weight(.semibold))
                    Text(component.id.summary).foregroundStyle(.secondary)
                }
                .padding(.bottom, 4)
            }

            if model.showDeveloperOptions { installedVersions }

            if !component.notes.isEmpty {
                Section("Notes") {
                    ForEach(component.notes, id: \.self) { note in
                        Label {
                            Text(note.text).fixedSize(horizontal: false, vertical: true)
                        } icon: {
                            Image(systemName: note.severity == .warning ? "exclamationmark.triangle.fill" : "info.circle")
                                .foregroundStyle(note.severity == .warning ? .orange : .secondary)
                        }
                    }
                }
            }

            Section("Detected files") {
                if component.artifacts.isEmpty {
                    Text("Nothing was found in the locations checked.").foregroundStyle(.secondary)
                }
                ForEach(component.artifacts) { artifact in
                    VStack(alignment: .leading, spacing: 3) {
                        HStack {
                            Image(systemName: artifact.exists ? "checkmark.circle.fill" : "xmark.circle")
                                .foregroundStyle(artifact.exists ? .green : .red)
                            Text(artifact.role).font(.callout.weight(.medium))
                            Spacer()
                            if let version = artifact.version {
                                Text(version).font(.caption.monospaced()).foregroundStyle(.secondary)
                            }
                            Text(artifact.source.rawValue)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .help("How this location was found")
                        }
                        PathText(path: artifact.path, exists: artifact.exists)
                        if let detail = artifact.detail {
                            Text(detail).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 2)
                }
            }

            if model.showDeveloperOptions { detectionPath }
        }
        .formStyle(.grouped)
        .onAppear { overrideText = currentOverride }
    }

    private var detectionPath: some View {
        Section {
            HStack {
                TextField(component.id.overrideHint, text: $overrideText)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.body, design: .monospaced))
                    .onSubmit(applyOverride)
                Button("Choose…", action: choosePath)
            }
            HStack {
                Button("Save Search Path", action: applyOverride)
                    .disabled(overrideText == currentOverride)
                Button("Use Automatic Detection") {
                    overrideText = ""
                    model.setOverride(nil, for: component.id)
                }
                .disabled(currentOverride.isEmpty)
            }
        } header: {
            Text("Component Search Path")
        } footer: {
            Text("Changes where Threshold XR looks when detecting this component. To run a compiled build, use Developer → Local Build Overrides.")
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var installedVersions: some View {
        let external = model.externalComponentRegistrations.filter { $0.component == component.id }
        let managed = model.buildCatalogue.installed.filter { $0.release.component == component.id.releaseComponent }
        let candidate = ExternalComponentRegistration(detected: component, context: model.context)
        if candidate != nil || !external.isEmpty || !managed.isEmpty {
            Section {
                ForEach(external) { registration in
                    let available = registration.isAvailable
                    VStack(alignment: .leading, spacing: 3) {
                        LabeledContent("Saved external build", value: registration.version ?? "Version unknown")
                        PathText(path: registration.path, exists: available)
                        if !available {
                            Text("Path unavailable").font(.caption).foregroundStyle(.secondary)
                        }
                        Button("Remove Saved Entry") { model.forgetExternalComponent(registration) }
                    }
                }
                ForEach(managed, id: \.directory) { release in
                    VStack(alignment: .leading, spacing: 3) {
                        LabeledContent("Managed", value: release.release.version)
                        PathText(path: release.directory.path)
                    }
                }
                if let candidate {
                    let previous = external.first { $0.id == candidate.id }
                    Button(previous == nil ? "Save Detected Version" : "Update Saved Version") {
                        model.registerExternalComponent(component.id)
                    }
                    .disabled(previous == candidate || model.isDiscoveringComponents)
                }
            } header: {
                Text("Installed Versions")
            } footer: {
                Text("Save an external version and path for future comparison.")
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var currentOverride: String {
        model.preferences.pathOverrides[component.id.rawValue] ?? ""
    }

    private func applyOverride() {
        let trimmed = overrideText.trimmingCharacters(in: .whitespaces)
        model.setOverride(trimmed.isEmpty ? nil : trimmed, for: component.id)
    }

    private func choosePath() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.treatsFilePackagesAsDirectories = false
        panel.allowsMultipleSelection = false
        panel.message = "Choose the location of \(component.id.displayName): \(component.id.overrideHint)"
        if panel.runModal() == .OK, let url = panel.url {
            overrideText = url.path
        }
    }
}
