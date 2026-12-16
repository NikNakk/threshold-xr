import SwiftUI
import ThresholdCore

struct GitHubBuildsView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var trialComponent: String?
    private var catalogue: BuildCatalogueController { model.buildCatalogue }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Component Releases").font(.title2.bold())
                Spacer()
                if catalogue.checking { ProgressView().controlSize(.small) }
                Button("Check for Updates") { Task { await catalogue.refresh(installer: model.releaseInstaller) } }
                    .disabled(catalogue.checking || (catalogue.lastChecked.map { Date().timeIntervalSince($0) < 60 } ?? false))
            }
            Text("Choose Try… to test a GitHub tag or installed version in a temporary stack with optional NotProton support.")
                .foregroundStyle(.secondary)
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(catalogue.components, id: \.self) { component in
                        row(component).padding(.vertical, 12)
                        Divider()
                    }
                }
            }
            if let error = catalogue.installError {
                Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.red).textSelection(.enabled)
            }
            if let message = catalogue.installMessage { Text(message).foregroundStyle(.green) }
            Text("Install downloads and verifies the files. Use in Native Apps updates the shared dependencies for future launches.")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                if let date = catalogue.lastChecked { Text("Last checked \(date.formatted(date: .omitted, time: .shortened))").font(.caption).foregroundStyle(.secondary) }
                Spacer()
                Button("Show Installed Files") { NSWorkspace.shared.open(ReleaseInstaller.defaultRoot()) }
                    .disabled(catalogue.installed.isEmpty)
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }.padding(24).frame(width: 740, height: 660)
        .background(Color(nsColor: .windowBackgroundColor))
        .sheet(isPresented: Binding(get: { trialComponent != nil }, set: { if !$0 { trialComponent = nil } })) {
            if let trialComponent { ComponentTrialView(component: trialComponent).environment(model) }
        }
        .task {
            if catalogue.lastChecked == nil { await catalogue.refresh(installer: model.releaseInstaller) }
        }
    }

    @ViewBuilder private func row(_ component: String) -> some View {
        let check = catalogue.checks[component]
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text(component).font(.headline)
                    Text(ReleaseRepository.repositories[component] ?? "").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if let build = check?.build {
                    let availability = build.availability(among: catalogue.installed)
                    VStack(alignment: .trailing, spacing: 3) {
                        Link(build.release.version, destination: build.page).font(.callout.monospaced())
                        Text(ByteCountFormatter.string(fromByteCount: build.release.artifacts.reduce(0) { $0 + $1.size }, countStyle: .file))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if catalogue.installing == component {
                        ProgressView("Installing…").controlSize(.small).frame(width: 130)
                    } else {
                        Button(availability.rawValue) {
                            Task { await catalogue.install(build, installer: model.releaseInstaller); await model.refreshReleaseStacks() }
                        }
                        .disabled(!availability.canInstall || catalogue.installing != nil || model.isInstallingRelease || check?.error != nil)
                        if availability == .installed,
                           ["threshold-runtime", "monado", "kosmickrisp", "xrizer"].contains(component),
                           let installed = catalogue.installed.first(where: { $0.release.component == component && $0.release.version == build.release.version }) {
                            Button("Use in Native Apps") {
                                Task { await model.managePackages("Updated shared \(component) package.") {
                                    try await $0.useRelease(installed)
                                } }
                            }.disabled(model.isManagingPackages || model.localPackages?.selected == nil)
                            .help("Use this component in the shared launch stack with the installed Monado service.")
                        }
                    }
                } else {
                    Text(check == nil ? "Checking…" : (component == "macos-wine-xr" ? "Public packages held; use local Steam setup" : "No complete release published"))
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            HStack {
                Button("Try…") { trialComponent = component }
                    .disabled(model.busyAction != nil || catalogue.installing != nil || model.isManagingPackages || model.isInstallingRelease)
                let versions = catalogue.installed.filter { $0.release.component == component }.map { $0.release.version }.sorted()
                if !versions.isEmpty { Text("Installed: " + versions.joined(separator: ", ")).font(.caption).foregroundStyle(.secondary) }
            }
            if let error = check?.error {
                Text("Check failed: " + error).font(.caption).foregroundStyle(.orange).textSelection(.enabled)
            }
        }
    }
}

private struct ComponentTrialView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let component: String
    @State private var baseID = ""
    @State private var tag = ""
    @State private var updatePlugin = false

    private var bases: [InstalledReleaseStack] {
        model.installedReleaseStacks.filter { $0.stack.releases.contains { $0.component == component } }
    }
    private var base: InstalledReleaseStack? { bases.first { $0.id == baseID } }
    private var currentTag: String? { base?.stack.releases.first { $0.component == component }?.tag }
    private var latest: AvailableComponentBuild? { model.buildCatalogue.checks[component]?.build }
    private var cached: [InstalledComponentRelease] {
        model.buildCatalogue.installed.filter { $0.release.component == component }.sorted { $0.release.built > $1.release.built }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Try \(component)").font(.title2.bold())
            if bases.isEmpty {
                Text("Install a release stack containing \(component) to use it as a base.")
            } else if model.stackActivationStatus?.active?.stackID.hasPrefix("trial-") == true {
                Text("Roll back the current trial from Components before starting another. This preserves your original rollback point.")
            } else {
                Picker("Base stack", selection: $baseID) {
                    ForEach(bases) { Text($0.id).tag($0.id) }
                }
                LabeledContent("Base version", value: currentTag ?? "—")
                HStack {
                    TextField("GitHub tag", text: $tag, prompt: Text("threshold-ci-…"))
                    Menu("Versions") {
                        Section("Recent GitHub releases") {
                            ForEach(model.buildCatalogue.checks[component]?.recentTags ?? [], id: \.self) { releaseTag in
                                Button(releaseTag) { tag = releaseTag }
                            }
                        }
                        ForEach(cached, id: \.directory) { item in
                            Button("Installed • \(item.release.version)") { tag = "threshold-" + item.release.version }
                        }
                    }.fixedSize()
                }
                Toggle("Update the NotProton plugin", isOn: $updatePlugin)
                    .disabled(model.windowsPluginInstalled)
                Text("This replaces one release pin, sets aside local overrides and interrupts XR sessions. The trial stays active until you roll back or switch stacks. Roll Back restores the previous setup, including NotProton.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                if model.isSwitchingStack { ProgressView("Preparing trial…").controlSize(.small) }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                if let base, model.stackActivationStatus?.active?.stackID.hasPrefix("trial-") != true {
                    Button("Download & Activate") { activate(base) }
                        .buttonStyle(.borderedProminent)
                        .disabled(tag.isEmpty || tag == currentTag || model.busyAction != nil || model.buildCatalogue.installing != nil)
                }
            }
        }
        .disabled(model.isSwitchingStack)
        .interactiveDismissDisabled(model.isSwitchingStack)
        .padding(22).frame(width: 550)
        .onAppear {
            baseID = bases.first { $0.id == model.localBuildOverrides?.baseID }?.id ?? bases.last?.id ?? ""
            tag = latest?.pin.tag ?? ""
            updatePlugin = model.windowsPluginInstalled || model.wantsWindowsGames
        }
        .alert(item: Binding(get: { model.stackActivationError }, set: { model.stackActivationError = $0 })) { error in
            Alert(title: Text(error.title), message: Text(error.message), dismissButton: .default(Text("OK")))
        }
    }

    private func activate(_ base: InstalledReleaseStack) {
        let requested = tag.trimmingCharacters(in: .whitespacesAndNewlines)
        let pin = latest?.pin.tag == requested ? latest?.pin : cached.first { $0.pin.tag == requested }?.pin
        Task {
            let catalogue = model.buildCatalogue
            catalogue.installMessage = nil
            catalogue.installError = nil
            if let message = await model.tryComponent(base: base, component: component, tag: requested,
                                                      knownPin: pin, updatePlugin: updatePlugin) {
                catalogue.installMessage = message
                dismiss()
            }
        }
    }
}
