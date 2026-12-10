import SwiftUI
import ThresholdCore

struct NotProtonCompositionView: View {
    private typealias Role = NotProtonComponentStore.Role

    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    private let context: DiscoveryContext
    private let store: NotProtonComponentStore
    private let installer: NotProtonPluginInstaller
    private let releases: ReleaseInstaller

    @State private var versions: [NotProtonComponentStore.Version] = []
    @State private var runnerID = ""
    /// A CrossOver Preview build whose NotProton tools the composition also serves.
    @State private var fexBuild = ""
    @State private var selection: [Role: String] = [:]
    /// The installed release stack whose releases fill the composition.
    @State private var stackID = ""
    @State private var stacks: [InstalledReleaseStack] = []
    @State private var confirmActivation = false
    /// The choices of the last successful build, restored when the composer opens.
    @State private var saved = SavedChoices.load()
    @State private var variants = false
    @State private var uevr: URL?
    @State private var built: URL?
    @State private var building = false
    @State private var showRegistration = false
    @State private var message: String?
    @State private var failed = false

    init(context: DiscoveryContext) {
        self.context = context
        store = NotProtonComponentStore(context: context)
        installer = NotProtonPluginInstaller(context: context)
        releases = ReleaseInstaller(root: ReleaseInstaller.defaultRoot(home: context.homeDirectory))
    }

    private var runner: NotProtonPluginInstaller.Runner? { baseRunners.first { $0.id == runnerID } }
    /// The base composition serves x86_64 Wine under Rosetta, including a CrossOver Preview
    /// build's Rosetta tool. The FEX choice below adds a Preview's FEX tool.
    private var baseRunners: [NotProtonPluginInstaller.Runner] { installer.runners.filter { $0.flavor == .rosetta } }
    private var previewBuilds: Set<String> { Set(installer.runners.filter { $0.flavor == .fex }.map(\.build)) }
    /// CrossOver Preview builds with a FEX tool; each also offers a Rosetta tool of the same build.
    private var fexBuilds: [String] { previewBuilds.sorted() }
    private var fexTools: [NotProtonPluginInstaller.Runner] {
        fexBuild.isEmpty ? [] : installer.runners.filter { $0.build == fexBuild && $0.id != runner?.id }
    }
    private var fexReady: Bool {
        fexBuild.isEmpty || (selection[.monadoArm64] != nil && !fexTools.isEmpty &&
            [Role.bridge, .dxmt].allSatisfy { role in versions.first { $0.id == selection[role] }?.fex == true })
    }
    private var monado: NotProtonComponentStore.Version? {
        versions.first { $0.role == .monado && $0.id == selection[.monado] }
    }
    /// The chosen bridge carries the Vulkan layer, so KosmicKrisp needs no Vulkan Wine.
    private var bridgeLayer: Bool { versions.first { $0.role == .bridge && $0.id == selection[.bridge] }?.vulkanLayer == true }
    /// Zink needs KosmicKrisp, and a way to hand its textures to the runtime: rebuilt Vulkan
    /// Wine, or the bridge's layer with a Zink build that uses it.
    private var zinkReady: Bool {
        guard selection[.zink] != nil else { return true }
        let zinkLayer = versions.first { $0.role == .zink && $0.id == selection[.zink] }?.vulkanLayer == true
        return selection[.kosmickrisp] != nil && (selection[.vulkanWine] != nil || (bridgeLayer && zinkLayer))
    }
    /// How the composition will give Vulkan games KosmicKrisp, as the preparer decides it.
    private var vulkanRoute: String {
        guard selection[.kosmickrisp] != nil else { return "None (choose KosmicKrisp x86_64)" }
        if bridgeLayer {
            let fex = selection[.kosmickrispArm64] != nil ? ", FEX included" : ""
            return "Unmodified Wine through the bridge's Vulkan layer\(fex)"
        }
        return selection[.vulkanWine] != nil ? "Rebuilt Vulkan Wine" : "None (needs a bridge with the Vulkan layer or rebuilt Vulkan Wine)"
    }
    private var vulkanReady: Bool {
        (selection[.vulkanWine] == nil || selection[.kosmickrisp] != nil) &&
            (selection[.kosmickrisp] == nil || selection[.vulkanWine] != nil || bridgeLayer) &&
            (selection[.kosmickrispArm64] == nil || (selection[.kosmickrisp] != nil && !fexBuild.isEmpty))
    }
    /// The chosen stack's Monado is not the running service, so installing the plugin
    /// alone would leave its clients mismatched: build, then switch to the stack.
    private var activationStack: InstalledReleaseStack? {
        guard let tag = monado?.buildTag, tag != store.activeMonadoTag else { return nil }
        return stacks.first { $0.id == stackID }
    }
    private var canCompose: Bool {
        runner != nil && Role.allCases.filter(\.required).allSatisfy { selection[$0] != nil } && vulkanReady &&
            zinkReady &&
            (selection[.uevr] == nil || uevr != nil) && fexReady
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Compose NotProton Plugin").font(.title2.bold())
                Spacer()
                Button("Register Version…") { showRegistration = true }.disabled(building)
            }
            Form {
                Section("Runner") {
                    if baseRunners.isEmpty { Text("Set up a NotProton Rosetta tool first.") }
                    Picker("NotProton tool", selection: $runnerID) {
                        Text("Choose a tool").tag("")
                        ForEach(baseRunners) { tool in
                            Text("\(tool.id) (\(tool.build))").tag(tool.id)
                        }
                    }
                    if let runner, previewBuilds.contains(runner.build), fexBuild != runner.build {
                        Text("To serve this Preview's FEX tool too, choose \(runner.build) under CrossOver Preview with FEX.")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    if !fexBuilds.isEmpty {
                        Picker("CrossOver Preview with FEX", selection: $fexBuild) {
                            Text("Not served").tag("")
                            ForEach(fexBuilds, id: \.self) { Text($0).tag($0) }
                        }
                        .help("Also serve this Preview build's FEX and Rosetta tools. Needs the Monado arm64 client and bridge and DXMT versions with arm64 halves.")
                        if !fexBuild.isEmpty {
                            Text(fexReady ? "Also serves \(fexTools.map(\.id).joined(separator: ", "))."
                                 : "Choose the Monado arm64 client, and bridge and DXMT versions that carry arm64 halves.")
                                .font(.callout).foregroundStyle(.secondary)
                        }
                    }
                    Picker("Take versions from stack", selection: $stackID) {
                        Text("None").tag("")
                        ForEach(stacks) { Text($0.id).tag($0.id) }
                    }
                    .help("Registers this stack's releases for the chosen tool and selects them.")
                    if stacks.isEmpty {
                        Text("Install a stack under Components first, or register versions by hand.")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    Toggle("Let the plugin select runner variants", isOn: $variants)
                        .help("Enable this when your NotProton build supports the plugin variants field.")
                }
                Section("Component versions") {
                    ForEach(Role.allCases.filter(\.required)) { role in versionPicker(role) }
                }
                Section("Optional components") {
                    ForEach(optionalRoles) { role in versionPicker(role) }
                    LabeledContent("Vulkan route", value: vulkanRoute)
                    Text("""
                        Vulkan games need KosmicKrisp x86_64, plus KosmicKrisp arm64 when serving a FEX tool. \
                        With a bridge that has the Vulkan layer, Wine stays unmodified. Rebuilt Vulkan Wine is \
                        only for bridges without the layer, or for a Zink too old to use it. \
                        UEVR Injector: flat Unreal games in VR.
                        """)
                        .font(.callout).foregroundStyle(.secondary)
                    if !vulkanReady {
                        Text("KosmicKrisp needs Vulkan Wine or a bridge with the Vulkan layer; KosmicKrisp arm64 also needs KosmicKrisp x86_64 and a FEX tool.")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    if selection[.uevr] != nil {
                        LabeledContent("UEVR release") {
                            Button(uevr?.lastPathComponent ?? "Choose Folder…") {
                                uevr = chooseFolder("Choose the UEVR release with UEVRBackend.dll.")
                            }
                        }
                    }
                }
            }
            .formStyle(.grouped)
            .disabled(building)
            if let message {
                Text(message).font(.callout).foregroundStyle(failed ? .red : .secondary).textSelection(.enabled)
            }
            HStack {
                if building { ProgressView().controlSize(.small) }
                if let built {
                    Button("Show Composition") { NSWorkspace.shared.activateFileViewerSelecting([built]) }
                }
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Build") { compose(install: false) }.disabled(!canCompose)
                if let stack = activationStack {
                    Button("Build and Activate Stack") { confirmActivation = true }
                        .buttonStyle(.borderedProminent)
                        .disabled(!canCompose || !installer.isNotProtonConfigured)
                        .help("Builds the plugin, then switches the Monado service to \(stack.id) and installs the plugin with it.")
                } else {
                    Button("Build and Install") { compose(install: true) }
                        .buttonStyle(.borderedProminent)
                        .disabled(!canCompose || !installer.isNotProtonConfigured || monado?.buildTag != store.activeMonadoTag)
                }
            }
            .disabled(building)
        }
        .padding(20)
        .frame(width: 640, height: 575)
        .interactiveDismissDisabled(building)
        .confirmationDialog("Switch to \(activationStack?.id ?? "this stack")?", isPresented: $confirmActivation) {
            Button("Build and Activate") { compose(install: true, activate: activationStack) }
        } message: {
            Text("Its Monado service replaces the running one, which interrupts any XR session. Roll Back under Components restores the current setup.")
        }
        .task {
            // Restore the last build's choices. Otherwise prefer a regular CrossOver tool and
            // serve an installed Preview's tools through it too.
            let preferred = baseRunners.first { !previewBuilds.contains($0.build) } ?? baseRunners.first
            runnerID = baseRunners.first { $0.id == saved?.runnerID }?.id ?? preferred?.id ?? ""
            fexBuild = saved.map { fexBuilds.contains($0.fexBuild) ? $0.fexBuild : "" } ?? fexBuilds.first ?? ""
            if let saved {
                variants = saved.variants
                uevr = saved.uevr.map { URL(fileURLWithPath: $0) }
            } else {
                let context = context
                variants = await Task.detached { NotProtonGameSettings(context: context).capabilities.pluginVariants }.value
            }
            await refresh()
            await chooseStack()
        }
        .onChange(of: runnerID) { _, _ in
            chooseCompatibleDefaults()
            Task { await useStack() }
        }
        .onChange(of: stackID) { _, _ in Task { await useStack() } }
        .onChange(of: fexBuild) { _, _ in Task { await useStack() } }
        .sheet(isPresented: $showRegistration) {
            NotProtonRegistrationView(store: store, releases: releases, context: context, defaultBuild: runner?.build) { version in
                await refresh()
                if choices(version.role).contains(where: { $0.id == version.id }) { selection[version.role] = version.id }
            }
        }
    }

    private var optionalRoles: [Role] {
        Role.allCases.filter { role in
            guard !role.required else { return false }
            if role == .vulkanWine {
                return model.showDeveloperOptions || selection[.vulkanWine] != nil || !bridgeLayer
            }
            return true
        }
    }

    private func choices(_ role: Role) -> [NotProtonComponentStore.Version] {
        versions.filter { $0.role == role && (!role.runnerBound || $0.runnerBuild == runner?.build) }
    }

    private func versionPicker(_ role: Role) -> some View {
        Picker(role.title, selection: Binding(
            get: { selection[role] ?? "" },
            set: {
                selection[role] = $0.isEmpty ? nil : $0
                // A FEX tool needs the arm64 driver beside the x86_64 one; take it when there is one.
                if role == .kosmickrisp {
                    let arm64 = choices(.kosmickrispArm64)
                    selection[.kosmickrispArm64] = $0.isEmpty || fexBuild.isEmpty ? nil
                        : selection[.kosmickrispArm64] ?? (arm64.count == 1 ? arm64.first?.id : nil)
                }
            }
        )) {
            Text(choices(role).isEmpty && role.runnerBound
                 ? "None registered for \(runner?.build ?? "this tool")"
                 : role.required ? "Choose a version" : "None").tag("")
            ForEach(choices(role)) { version in
                Text(describe(version)).tag(version.id)
            }
        }
    }

    private func remember() {
        let chosen = selection.filter { !$0.key.required }
        let external = chosen.filter { role, id in versions.first { $0.id == id && $0.role == role }?.releaseManifestSHA256 == nil }
        let choices = SavedChoices(runnerID: runnerID, fexBuild: fexBuild, variants: variants,
                                   optional: chosen.keys.map(\.rawValue).sorted(),
                                   external: Dictionary(uniqueKeysWithValues: external.map { ($0.key.rawValue, $0.value) }),
                                   uevr: uevr?.path)
        choices.save()
        saved = choices
    }

    private func describe(_ version: NotProtonComponentStore.Version) -> String {
        var notes = [version.releaseManifestSHA256 == nil ? "external folder" : "release"]
        if version.fex == true { notes.append("arm64") }
        if version.vulkanLayer == true { notes.append("Vulkan layer") }
        return "\(version.label) (\(notes.joined(separator: ", ")))"
    }

    /// Prefers the active stack when it is a release stack, otherwise the newest installed one.
    private func chooseStack() async {
        stacks = await releases.installedStacks().sorted { $0.id > $1.id }
        let active = (try? StackActivation(context: context).status())?.active?.stackID
        stackID = stacks.first { $0.id == active }?.id ?? stacks.first?.id ?? ""
    }

    private func refresh() async {
        do {
            versions = try await store.versions()
            chooseCompatibleDefaults()
        } catch {
            message = error.localizedDescription
            failed = true
        }
    }

    /// Registers the chosen stack's releases for the chosen tool's build, reusing earlier
    /// registrations, and selects them. Other roles keep their choices.
    private func useStack() async {
        guard let runner, !building, let stack = stacks.first(where: { $0.id == stackID }) else { return }
        let pinned = NotProtonComponentStore.releases(of: stack.stack, installed: await releases.installedComponents())
        guard !pinned.isEmpty else { return }
        building = true
        message = "Registering the component versions from \(stack.id)…"
        failed = false
        defer { building = false }
        do {
            let registered = try await store.register(pinned, runnerBuild: runner.build)
            versions = try await store.versions()
            // Optional roles change only if already chosen: UEVR needs a folder.
            let fex = !fexBuild.isEmpty
            let wanted = Set(saved?.optional ?? [])
            let autoVulkan = registered[.bridge]?.vulkanLayer == true
            for (role, version) in registered
            where role.required || role == .monadoArm64 || selection[role] != nil || wanted.contains(role.rawValue) ||
                (saved == nil && autoVulkan && (role == .kosmickrisp || (role == .zink && version.vulkanLayer == true))) ||
                (role == .kosmickrispArm64 && fex && (selection[.kosmickrisp] != nil || wanted.contains(Role.kosmickrisp.rawValue) || (saved == nil && autoVulkan))) {
                selection[role] = version.id
            }
            // Versions registered by hand, such as a local build, that the last build used.
            for (key, id) in saved?.external ?? [:] {
                if let role = Role(rawValue: key), selection[role] == nil, choices(role).contains(where: { $0.id == id }) {
                    selection[role] = id
                }
            }
            if !fex { selection[.kosmickrispArm64] = nil; selection[.monadoArm64] = nil }
            message = "Selected the component versions from \(stack.id)."
        } catch {
            message = "Could not register the versions from \(stack.id): \(error.localizedDescription)"
            failed = true
        }
    }

    private func chooseCompatibleDefaults() {
        for role in Role.allCases {
            let applicable = choices(role)
            if let selected = selection[role], applicable.contains(where: { $0.id == selected }) { continue }
            if role == .monado || role == .monadoArm64 {
                let compatible = applicable.filter { $0.buildTag == store.activeMonadoTag }
                selection[role] = compatible.count == 1 ? compatible.first?.id : nil
            } else {
                selection[role] = role.required && applicable.count == 1 ? applicable.first?.id : nil
            }
        }
    }

    private func compose(install: Bool, activate stack: InstalledReleaseStack? = nil) {
        guard let runner, let tag = monado?.buildTag else { return }
        building = true
        message = nil
        let fexTools = fexTools, variants = variants, uevr = selection[.uevr] == nil ? nil : uevr
        // The arm64 client and driver only serve FEX tools.
        let selection = fexTools.isEmpty ? selection.filter { ![.monadoArm64, .kosmickrispArm64].contains($0.key) } : selection
        Task {
            defer { building = false }
            do {
                let output = try await store.compose(selection, runner: runner, monadoTag: tag, variants: variants, uevr: uevr,
                                                     fex: fexTools)
                built = output
                remember()
                if let stack {
                    let receipt = try await Task.detached { [context] in
                        try await StackActivation(context: context).activate(release: stack, composition: output)
                    }.value
                    message = "Activated \(stack.id) (Monado \(receipt.buildTag)) with this plugin. Restart Steam to load it."
                } else if install {
                    let tools = try await Task.detached { [store, installer] in
                        guard store.activeMonadoTag == tag else {
                            throw ReleaseError.invalid("The registered Monado service changed. Choose a matching client to install.")
                        }
                        return try installer.install(from: output, matchingMonadoTag: tag)
                    }.value
                    message = "Installed for \(tools.joined(separator: ", ")). Restart Steam to load the plugin."
                } else {
                    message = "Built a composition for \(tag)."
                }
                failed = false
            } catch {
                message = error.localizedDescription
                failed = true
            }
        }
    }
}

private struct NotProtonRegistrationView: View {
    private typealias Role = NotProtonComponentStore.Role
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let store: NotProtonComponentStore
    let releases: ReleaseInstaller
    let context: DiscoveryContext
    let defaultBuild: String?
    let registered: (NotProtonComponentStore.Version) async -> Void

    @State private var role: Role = .monado
    @State private var installed: [InstalledComponentRelease] = []
    /// The installed stacks pinning each release, by manifest hash, and the active stack.
    @State private var stacks: [String: [String]] = [:]
    @State private var activeStack: String?
    @State private var releaseID = ""
    @State private var directory: URL?
    @State private var label = ""
    @State private var build = ""
    @State private var isRegistering = false
    @State private var error: String?

    /// The active stack's release first, then newest first.
    private var matchingReleases: [InstalledComponentRelease] {
        installed.filter { $0.release.component == role.releaseComponent }.sorted { a, b in
            let (activeA, activeB) = (isActive(a), isActive(b))
            return activeA != activeB ? activeA : a.release.built > b.release.built
        }
    }

    private func isActive(_ release: InstalledComponentRelease) -> Bool {
        activeStack.map { stacks[release.manifestSHA256, default: []].contains($0) } ?? false
    }

    private func sourceTitle(_ release: InstalledComponentRelease) -> String {
        let pinning = stacks[release.manifestSHA256, default: []]
        let date = release.release.built.prefix(10)
        guard !pinning.isEmpty else { return "\(release.release.version), built \(date), in no installed stack" }
        let names = pinning.map { $0 == activeStack ? "\($0) (active)" : $0 }
        return "\(release.release.version), built \(date), in \(names.joined(separator: ", "))"
    }

    private func chooseActiveRelease() {
        releaseID = matchingReleases.first(where: isActive)?.manifestSHA256 ?? ""
    }
    private var installedRelease: InstalledComponentRelease? {
        matchingReleases.first { $0.manifestSHA256 == releaseID }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Register a Component Version").font(.title2.bold())
            Form {
                Picker("Component", selection: $role) {
                    ForEach(Role.allCases) { Text($0.title).tag($0) }
                }
                if !matchingReleases.isEmpty {
                    Picker("Source", selection: $releaseID) {
                        Text("External folder").tag("")
                        ForEach(matchingReleases, id: \.manifestSHA256) { release in
                            Text(sourceTitle(release)).tag(release.manifestSHA256)
                        }
                    }
                }
                if installedRelease == nil {
                    LabeledContent("External folder") {
                        Button(directory?.lastPathComponent ?? "Choose Folder…") {
                            directory = chooseFolder("Choose the packaged folder for \(role.title).")
                        }
                    }
                    TextField("Version name", text: $label)
                }
                if role.runnerBound { TextField("CrossOver build", text: $build) }
            }
            .disabled(isRegistering)
            if let error { Text(error).foregroundStyle(.red).textSelection(.enabled) }
            HStack {
                if isRegistering { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Register", action: register)
                    .keyboardShortcut(.defaultAction)
                    .disabled((installedRelease == nil && (directory == nil || label.trimmingCharacters(in: .whitespaces).isEmpty))
                              || (role.runnerBound && build.isEmpty))
            }
            .disabled(isRegistering)
        }
        .padding(20)
        .frame(width: 640)
        .interactiveDismissDisabled(isRegistering)
        .task {
            build = defaultBuild ?? ""
            installed = await releases.installedComponents()
            for stack in await releases.installedStacks() {
                for pin in stack.stack.releases { stacks[pin.manifestSHA256, default: []].append(stack.id) }
            }
            activeStack = (try? StackActivation(context: context).status())?.active?.stackID
            chooseActiveRelease()
        }
        .onChange(of: role) { _, _ in
            chooseActiveRelease()
            directory = nil
            label = ""
            error = nil
        }
    }

    private func register() {
        let release = installedRelease
        guard let source = release?.directory ?? directory else { return }
        isRegistering = true
        error = nil
        Task {
            defer { isRegistering = false }
            do {
                let version = try await store.register(role, directory: source, label: release?.release.version ?? label,
                                                       runnerBuild: role.runnerBound ? build : nil, release: release)
                await registered(version)
                dismiss()
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}

@MainActor private func chooseFolder(_ message: String) -> URL? {
    let panel = NSOpenPanel()
    panel.canChooseFiles = false
    panel.canChooseDirectories = true
    panel.message = message
    return panel.runModal() == .OK ? panel.url : nil
}

/// What the composer selected last time, by role name, so that a new stack builds the same plugin.
private struct SavedChoices: Codable {
    var runnerID: String
    var fexBuild: String
    var variants: Bool
    /// Optional roles that were chosen, whether from a stack or registered by hand.
    var optional: [String]
    /// Optional roles filled by a hand-registered version, by version ID.
    var external: [String: String]
    var uevr: String?

    private static let key = "NotProtonComposerChoices"
    static func load() -> SavedChoices? {
        UserDefaults.standard.data(forKey: key).flatMap { try? JSONDecoder().decode(SavedChoices.self, from: $0) }
    }
    func save() {
        if let data = try? JSONEncoder().encode(self) { UserDefaults.standard.set(data, forKey: Self.key) }
    }
}
