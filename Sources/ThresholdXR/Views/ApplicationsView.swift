import AppKit
import UniformTypeIdentifiers
import SwiftUI
import ThresholdCore

struct ApplicationsView: View {
    /// Shows only this source's applications; nil shows every source.
    var source: ApplicationCatalog.Source?
    @Environment(AppModel.self) private var model
    @State private var editor: ApplicationEditorDraft?
    @State private var importSelection: QuestAPKSelection?
    @State private var importError: String?
    @State private var removal: RuntimeRemoval?
    @State private var showSteamSetup = false

    private struct RuntimeRemoval {
        let target: LaunchTarget
        let profile: FrameworkProfile
        let data: Data

        var details: String {
            let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            let android = object?["android"] as? [String: Any]
            let expansion = android?["obb"] == nil ? "" : "\nIncludes an OBB expansion."
            return "\(profile.id)\(expansion)\n\nThe launch profile will move to Trash. Game files stay on disk."
        }
    }

    var body: some View {
        ScrollViewReader { proxy in
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Text("Start an application straight into the headset. If Threshold Home is running, it hands the headset over and takes it back when the app ends. Launched apps keep running if you quit Threshold XR.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if showsImport || showsAdd {
                    HStack {
                        if showsImport {
                            Button("Import Quest APK…", systemImage: "square.and.arrow.down") { importAPK() }
                        }
                        if showsAdd {
                            Button("Add Application…", systemImage: "plus") { editManual() }
                        }
                    }
                }
                Text(guidance)
                    .font(.callout).foregroundStyle(.secondary)
                catalog
                history

                Text("Any OpenXR application can also be started from Finder, the Dock or a terminal; it finds Monado through the system OpenXR registration without Threshold XR running.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .padding(24)
            .frame(maxWidth: 960, alignment: .leading)
        }
        .onChange(of: model.applicationToReveal, initial: true) { _, id in reveal(id, proxy: proxy) }
        }
        .sheet(item: $importSelection) { selection in QuestAPKImportView(apk: selection.url).environment(model) }
        .sheet(item: $editor) { draft in ApplicationEditorView(draft: draft).environment(model) }
        .sheet(isPresented: $showSteamSetup) { NotProtonSetupView(context: model.context).environment(model) }
        .alert("Application settings", isPresented: Binding(get: { importError != nil }, set: { if !$0 { importError = nil } })) {
            Button("OK") { importError = nil }
        } message: { Text(importError ?? "") }
        .confirmationDialog(
            removal.map { "Remove \($0.target.title)?" } ?? "Remove application?",
            isPresented: Binding(get: { removal != nil }, set: { if !$0 { removal = nil } }),
            titleVisibility: .visible, presenting: removal
        ) { selected in
            Button("Remove Profile", role: .destructive) { removeRuntime(selected) }
        } message: { selected in
            Text(selected.details)
        }
        .toolbar {
            ToolbarItem {
                Button {
                    Task { await model.discoverComponents() }
                } label: {
                    Label("Reload Catalog", systemImage: "arrow.clockwise")
                }
                .help("Read Threshold Home's application catalog again")
            }
        }
    }

    /// Scrolls to an application another page asked for (the VR catalogue's "Show in
    /// Applications") and highlights it for a moment.
    private func reveal(_ id: String?, proxy: ScrollViewProxy) {
        guard let id, sources.contains(where: { model.applications.targets(from: $0).contains { $0.id == id } }) else { return }
        model.applicationToReveal = nil
        Task { @MainActor in
            await Task.yield()
            withAnimation { proxy.scrollTo(id, anchor: .center) }
            model.highlightedApplication = id
            try? await Task.sleep(for: .seconds(2))
            if model.highlightedApplication == id {
                withAnimation(.easeOut(duration: 0.6)) { model.highlightedApplication = nil }
            }
        }
    }

    /// Quest APKs become threshold-runtime profiles; Add Application writes a manual entry.
    private var showsImport: Bool { source == nil || source == .framework }
    private var showsAdd: Bool { source == nil || source == .shellCatalog }

    private var guidance: String {
        switch source {
        case .framework: "Import a Quest APK to inspect its engine and preparation requirements. Runtime apps can be edited or removed here."
        case .shellCatalog: "Add any OpenXR app or script, then edit it here."
        case .native: "Supported Mac games installed through Steam. Each has its own settings."
        case .steam: "VR games installed in macOS Steam, and games that a VR mod adds VR to. Manage them in Steam; choose ⓘ for install details."
        case nil: "Import a Quest APK to inspect its engine and preparation requirements. Runtime and manual apps can be edited here, and Mac games have their own settings; manage Steam applications in Steam."
        }
    }

    private func editManual(_ id: String? = nil) {
        do { editor = try .manual(context: model.context, id: id) }
        catch { importError = error.localizedDescription }
    }

    private func editRuntime(_ target: LaunchTarget) {
        let context = model.context
        Task {
            do {
                let profiles = try await Task.detached { try FrameworkCatalog.load(context: context) }.value
                guard let profile = profiles.first(where: { $0.id == target.frameworkProfileID }) else {
                    throw ApplicationEditingError.invalid("This profile is no longer available. Reload the list.")
                }
                let url = URL(fileURLWithPath: profile.path)
                let data = try Data(contentsOf: url)
                editor = ApplicationEditorDraft(source: .framework, url: url, original: data, originalID: profile.id, json: data)
            } catch { importError = error.localizedDescription }
        }
    }

    private func confirmRemoval(_ target: LaunchTarget) {
        let context = model.context
        Task {
            do {
                removal = try await Task.detached {
                    let profiles = try FrameworkCatalog.load(context: context)
                    guard let profile = profiles.first(where: { $0.id == target.frameworkProfileID }) else {
                        throw ApplicationEditingError.invalid("This profile is no longer available. Reload the list.")
                    }
                    let data = try Data(contentsOf: URL(fileURLWithPath: profile.path))
                    return RuntimeRemoval(target: target, profile: profile, data: data)
                }.value
            } catch { importError = error.localizedDescription }
        }
    }

    private func removeRuntime(_ selected: RuntimeRemoval) {
        guard model.launches.activeRecord(for: selected.target.id) == nil else {
            importError = "Stop this application before removing its profile."
            return
        }
        do {
            try ApplicationEditing.removeProfile(at: URL(fileURLWithPath: selected.profile.path),
                                                 id: selected.profile.id, original: selected.data, context: model.context)
            Task { await model.discoverComponents() }
        } catch { importError = error.localizedDescription }
    }

    private func importAPK() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "apk") ?? .data]
        panel.message = "Select a downloaded Quest APK to inspect it and choose preparation options."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        importSelection = QuestAPKSelection(url: url)
    }

    // MARK: Catalog

    @ViewBuilder
    private func section(_ source: ApplicationCatalog.Source) -> some View {
        let targets = model.applications.targets(from: source)
        HStack {
            Text(source.title).font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
            if source == .steam {
                Spacer()
                Button("Set Up Windows Games…") { showSteamSetup = true }
            }
        }
        .padding(.horizontal, 8)
        .padding(.top, source == sources.first ? 4 : 16)
        .padding(.bottom, 4)
        if let error = model.applications.problem(source) {
            Label(error, systemImage: "exclamationmark.triangle")
                .foregroundStyle(.orange)
                .padding(8)
        } else if targets.isEmpty {
            Text(emptyText(source))
                .foregroundStyle(.secondary)
                .padding(8)
        }
        ForEach(targets) { target in
            Divider()
            ApplicationRow(target: target, duplicateTitle: source == .framework && targets.filter { $0.title == target.title }.count > 1, edit: {
                if source == .shellCatalog { editManual(target.id) }
                else { editRuntime(target) }
            }, remove: source == .framework ? { confirmRemoval(target) } : nil)
            .id(target.id)
        }
        if source == .steam {
            Divider()
            // Games we can set up before they are installed are found in Steam's own copy of the library.
            HStack(alignment: .firstTextBaseline) {
                Text("Don't see a game you own? Most appear once they are installed. If it still isn't here, open your library in Steam, then reload this list.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button("Reload") { Task { await model.discoverComponents() } }
                    .buttonStyle(.link)
            }
            .font(.callout)
            .padding(8)
        }
    }

    private func emptyText(_ source: ApplicationCatalog.Source) -> String {
        switch source {
        case .shellCatalog: return "No manually configured applications. Choose Add Application to create one."
        case .framework: return "threshold-runtime provides no applications."
        case .native: return "None of the games the native games package supports are installed."
        case .steam: return "Steam has no VR games installed."
        }
    }

    private var sources: [ApplicationCatalog.Source] {
        if let source { return [source] }
        return ApplicationCatalog.Source.allCases.filter(model.showsApplications(from:))
    }

    private var catalog: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(sources, id: \.self) { section($0) }
            }
        } label: {
            HStack {
                Text("Applications").font(.headline)
                Spacer()
                if model.showDeveloperOptions {
                    Button("Reveal Catalog File") { model.reveal(ShellAppCatalog.url(context: model.context).path) }
                        .buttonStyle(.link)
                        .help("Threshold Home's apps.json, shared by Threshold XR and Threshold Home")
                }
            }
        }
    }

    // MARK: History

    @ViewBuilder
    private var history: some View {
        let shown = source.map { Set(model.applications.targets(from: $0).map(\.id)) }
        let records = model.launches.records.reversed().filter { shown?.contains($0.targetID) ?? true }
        if !records.isEmpty {
            GroupBox {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(records.prefix(20))) { record in
                        LaunchHistoryRow(record: record)
                        if record.id != records.prefix(20).last?.id { Divider() }
                    }
                }
            } label: {
                Text("Recent launches").font(.headline)
            }
        }
    }
}

private struct ApplicationRow: View {
    @Environment(AppModel.self) private var model
    @State private var showWindowsPreset = false
    @State private var showSessionRecording = false
    @State private var showNativeSettings = false
    @State private var showDetails = false
    @State private var showGameSetup = false
    @State private var showSteamVersion = false
    @State private var versionStatus: SteamVersionSetup.Status?
    @State private var gameStatus: GameSetup.Status?
    @State private var recommendedStatus: RecommendedSettings.Status?
    @State private var recommendedChoice = RecommendedSettings.Choice()
    @State private var storeInfo: SteamStoreInfo?
    let target: LaunchTarget
    let duplicateTitle: Bool
    var edit: () -> Void
    var remove: (() -> Void)?

    var body: some View {
        let active = model.launches.activeRecord(for: target.id)
        let latest = model.launches.latestRecord(for: target.id)
        let found = model.launches.preflight(target, monado: model.monado)
        let issues = found
            .filter { !(active != nil && $0.message.contains("already running")) }
            // These games show the reason themselves.
            .filter { (target.gameSetup == nil && target.steamVersion == nil && target.recommendedSettings == nil) || target.unavailableReasons.isEmpty || !$0.message.localizedCaseInsensitiveContains(target.unavailableReasons[0].trimmingCharacters(in: ["."])) }

        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 12) {
                if let appID = target.steamAppID {
                    SteamHeaderImage(appID: appID, fallbackSymbol: symbol)
                } else {
                    Image(systemName: symbol)
                        .font(.title2)
                        .frame(width: 32)
                        .foregroundStyle(.secondary)
                }
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 8) {
                        Text(target.title).font(.headline)
                        Button { showDetails.toggle() } label: {
                            Image(systemName: "info.circle")
                        }
                        .buttonStyle(.borderless)
                        .foregroundStyle(.secondary)
                        .help(target.steamAppID == nil ? "Show the path and launch details" : "Show install folder, Steam app ID and launch details")
                        .popover(isPresented: $showDetails, arrowEdge: .bottom) {
                            VStack(alignment: .leading, spacing: 6) { technicalDetails }
                                .padding(14)
                                .frame(width: 420, alignment: .leading)
                                .environment(model)
                        }
                        if let mod = target.steamVRMod {
                            Text(mod.title)
                                .font(.caption.weight(.medium))
                                .padding(.horizontal, 6).padding(.vertical, 1)
                                .background(.quaternary, in: Capsule())
                                .help("Not a VR game in Steam: runs in VR through \(mod.title)")
                        }
                        if let setup = target.gameSetup {
                            Text(setup.recipe.mod.name)
                                .font(.caption.weight(.medium))
                                .padding(.horizontal, 6).padding(.vertical, 1)
                                .background(.quaternary, in: Capsule())
                                .help("Not a VR game in Steam: runs in VR through the \(setup.recipe.mod.name) mod")
                        }
                        if let version = target.steamVersion {
                            Text("\(version.game.platform.title) version")
                                .font(.caption.weight(.medium))
                                .padding(.horizontal, 6).padding(.vertical, 1)
                                .background(.quaternary, in: Capsule())
                                .help("Threshold XR runs the game's \(version.game.platform.title) version")
                        }
                        if let record = active ?? latest {
                            StatusPill(text: record.phase.title, tone: record.phase.tone)
                        }
                    }
                    // Steam and Mac game subtitles only repeat the section name: the store
                    // description takes their place.
                    if target.steamAppID == nil, let subtitle = target.subtitle {
                        Text(subtitle)
                            .font(.callout)
                            .foregroundStyle(.primary.opacity(0.75))
                            .lineLimit(3)
                            .fixedSize(horizontal: false, vertical: true)
                    } else if let description = storeInfo?.shortDescription {
                        Text(description)
                            .font(.callout)
                            .foregroundStyle(.primary.opacity(0.75))
                            .lineLimit(3)
                            .fixedSize(horizontal: false, vertical: true)
                            .help(description)
                    }
                    if duplicateTitle, let id = target.frameworkProfileID {
                        // Tells apart runtime profiles that share a name.
                        Text(id).font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                }
                Spacer()
                controls(active: active, latest: latest, canLaunch: LaunchPreflight.canLaunch(found))
            }
            if let problem = (active ?? latest)?.monadoProblem {
                Label {
                    Text("While this app ran, Monado reported: \(problem)").font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                }
                .padding(.leading, 44)
            }
            if gameStatus?.isInstalled == true, let problem = gameStatus?.vrProblem {
                Label {
                    Text(problem).font(.callout).fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                }
                .padding(.leading, 44)
            }
            if let versionStatus, versionStatus.isSetUp || !versionStatus.isMacSupported, let problem = versionStatus.problem {
                Text(problem).font(.caption).foregroundStyle(.secondary).padding(.leading, 44)
            }
            if let recommendedStatus, target.recommendedSettings != nil {
                if let attention = recommendedStatus.attention {
                    Label {
                        Text(attention).font(.callout).fixedSize(horizontal: false, vertical: true)
                    } icon: {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    }
                    .padding(.leading, 44)
                } else {
                    Text(recommendedStatus.summary).font(.caption).foregroundStyle(.secondary).padding(.leading, 44)
                }
                if case .inUse = recommendedStatus, let choice = target.recommendedSettings?.game.steamChoice {
                    Text("If you start it from Steam instead, choose \(choice.name) there.")
                        .font(.caption).foregroundStyle(.secondary).padding(.leading, 44)
                }
            }
            ForEach(issues, id: \.self) { issue in
                Label {
                    Text(issue.message).font(.callout).fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: issue.severity.icon).foregroundStyle(issue.severity.color)
                }
                .padding(.leading, 44)
            }
        }
        .padding(10)
        .background(Color.accentColor.opacity(model.highlightedApplication == target.id ? 0.15 : 0),
                    in: RoundedRectangle(cornerRadius: 8))
        .task(id: target.steamAppID) {
            guard let appID = target.steamAppID else { storeInfo = nil; return }
            let context = model.context
            storeInfo = SteamStoreInfo.cached(appID: appID, context: context)
            if storeInfo == nil { storeInfo = await SteamStoreInfo.load(appID: appID, context: context) }
        }
        // Reads the game's folder again whenever the list reloads or the setup window closes.
        .task(id: "\(target.hashValue) \(showGameSetup) \(active == nil)") {
            guard let setup = target.gameSetup else { return }
            gameStatus = await Task.detached { try? setup.status() }.value
        }
        .task(id: "\(target.hashValue) \(showSteamVersion) \(active == nil)") { await updateVersion() }
        // Steam may have finished a download while the player was there.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            guard target.steamVersion != nil else { return }
            Task {
                await updateVersion()
                if let versionStatus, versionStatus.problem != target.unavailableReasons.first { await model.discoverComponents() }
            }
        }
        // Also after a preset is saved, which takes over from the recommended settings.
        .task(id: "\(target.hashValue) \(showWindowsPreset) \(active == nil)") {
            guard target.recommendedSettings != nil, !showWindowsPreset else { return }
            await updateRecommended {}
        }
        .sheet(isPresented: $showGameSetup) {
            if let setup = target.gameSetup { GameSetupView(setup: setup).environment(model) }
        }
        .sheet(isPresented: $showSteamVersion) {
            if let version = target.steamVersion { SteamVersionView(setup: version).environment(model) }
        }
        .sheet(isPresented: $showNativeSettings) {
            if let game = target.nativeGame { NativeGameSettingsView(game: game).environment(model) }
        }
        .sheet(isPresented: $showSessionRecording) { SessionRecordingView(target: target, context: model.context) }
        .sheet(isPresented: $showWindowsPreset) {
            if let appID = target.steamAppID {
                NotProtonPresetView(title: target.title, appID: appID,
                                    settings: NotProtonGameSettings(context: model.context))
            }
        }
    }

    private func updateVersion() async {
        guard let version = target.steamVersion else { return }
        versionStatus = await Task.detached { version.status() }.value
    }

    /// Applies a change to the recommended settings, then reads what the next start will use.
    private func updateRecommended(_ change: @escaping @Sendable () throws -> Void) async {
        guard let settings = target.recommendedSettings else { return }
        let changes = DebugSnapshot.outputDirectory == nil
        let result = await Task.detached { () -> (RecommendedSettings.Status, RecommendedSettings.Choice) in
            do {
                try change()
                return (changes ? try settings.settle() : settings.status(), try settings.choice())
            } catch { return (.unavailable(error.localizedDescription), (try? settings.choice()) ?? .init()) }
        }.value
        (recommendedStatus, recommendedChoice) = result
    }

    @ViewBuilder
    private func recommendedToggles(_ settings: RecommendedSettings) -> some View {
        Toggle(settings.game.isTrial ? "Use Recommended Settings (Trial)" : "Use Recommended Settings", isOn: Binding(
            get: { recommendedChoice.isOn },
            set: { value in Task { await updateRecommended { try settings.choose(isOn: value) } } }))
        if settings.offersFoveation {
            Toggle("Eye-Tracked Foveation", isOn: Binding(
                get: { recommendedChoice.foveation },
                set: { value in Task { await updateRecommended { try settings.choose(foveation: value) } } }))
                .disabled(!recommendedChoice.isOn)
        }
    }

    private func playing(_ mode: GamePlayMode) -> LaunchTarget {
        var target = target
        target.playMode = mode
        return target
    }

    private var symbol: String {
        target.systemImage ?? (target.kind == .appBundle ? "app" : "terminal")
    }

    /// Paths, IDs and arguments, shown behind each row's info button.
    @ViewBuilder
    private var technicalDetails: some View {
        if let id = target.frameworkProfileID {
            Text("Profile \(id)").font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
        }
        if let report = target.guestDependencies {
            Text(report.stack.map { "Stack \($0.id)" } ?? "Profile defaults")
                .font(.caption.monospaced()).textSelection(.enabled)
            if report.runner.differsFromSelection {
                Text("The runner differs from the one selected by the stack.")
                    .font(.caption).foregroundStyle(.orange)
            }
            DisclosureGroup("Resolved components") {
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(report.components.keys.sorted(), id: \.self) { name in
                            if let component = report.components[name] {
                                Text("\(name) · \(component.source.replacingOccurrences(of: "_", with: " "))")
                                    .font(.caption.weight(.medium))
                                Text(component.path ?? "Unresolved").font(.caption.monospaced())
                                    .foregroundStyle(.secondary).textSelection(.enabled)
                            }
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }.frame(maxHeight: 230)
            }
        }
        if let folder = target.steamInstallFolder {
            // The target's URL is steam://... (or the game's app), so show where Steam installed it.
            PathText(path: folder.path, exists: FileManager.default.fileExists(atPath: folder.path))
            if let appID = target.steamAppID {
                Text("Steam app \(String(appID))")
                    .font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
            }
            if target.source == .steam {
                Text(target.url.absoluteString)
                    .font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
            } else if target.url.isFileURL {
                PathText(path: target.url.path, exists: FileManager.default.fileExists(atPath: target.url.path))
            }
        } else {
            PathText(path: target.url.path, exists: FileManager.default.fileExists(atPath: target.url.path))
        }
        if !target.arguments.isEmpty, target.source != .native {
            Text("Arguments: \(target.arguments.joined(separator: " "))")
                .font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
        }
    }

    @ViewBuilder
    private func controls(active: LaunchRecord?, latest: LaunchRecord?, canLaunch: Bool) -> some View {
        HStack(spacing: 8) {
            if target.source == .native {
                Button("Settings…") { showNativeSettings = true }
                    .help("The same settings as the game's headset menu")
            } else if target.gameSetup != nil {
                if gameStatus?.isInstalled == true {
                    Button("VR Mod…") { showGameSetup = true }
                        .help("Update, repair or remove the mod")
                }
            } else if let version = target.steamVersion {
                if versionStatus?.isSetUp == true {
                    Button(version.game.platform == .android ? "Setup and Saves…" : "Setup…") { showSteamVersion = true }
                }
            } else if target.source != .steam {
                Button("Edit…", action: edit).disabled(active != nil)
                if let remove {
                    Button("Remove…", action: remove).disabled(active != nil)
                }
            } else {
                let canEditPreset = model.notProtonCapabilities?.gameSettings == true
                let canRecord = model.showDeveloperOptions && model.notProtonCapabilities?.recording == true
                if target.steamAppID != nil && (canEditPreset || canRecord || target.recommendedSettings != nil) {
                    Menu("VR Settings") {
                        if let settings = target.recommendedSettings { recommendedToggles(settings) }
                        if canEditPreset {
                            Button("Edit Windows XR Preset…") { showWindowsPreset = true }
                        }
                        if canRecord {
                            Button("Record a Session…") { showSessionRecording = true }
                        }
                    }
                }
                Button("Manage in Steam") {
                    if let id = target.steamAppID, let url = URL(string: "steam://nav/games/details/\(id)") {
                        NSWorkspace.shared.open(url)
                    }
                }
            }
            if let log = (active ?? latest)?.logURL {
                Button("Log") { model.open(log.path) }
                    .help("Open this launch's output log")
            }
            if let active {
                Button(role: .destructive) {
                    model.stopLaunch(active)
                } label: {
                    Label("Stop", systemImage: "stop.fill")
                }
                .disabled(active.phase == .stopping)
                .help("Ask the app to quit; it is forced to quit after a few seconds")
            } else if target.gameSetup != nil {
                if let gameStatus, gameStatus.isInstalled {
                    let flat = model.launches.preflight(playing(.flat), monado: model.monado)
                    Button("Play Flat") { model.launch(playing(.flat)) }
                        .disabled(model.isSwitchingStack || !LaunchPreflight.canLaunch(flat))
                        .help("Play on the desktop, without the headset")
                    Button {
                        model.launch(playing(.vr))
                    } label: {
                        Label("Play in VR", systemImage: "play.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.isSwitchingStack || gameStatus.vrProblem != nil || !canLaunch)
                } else {
                    Button("Set Up VR…") { showGameSetup = true }
                        .buttonStyle(.borderedProminent)
                        .disabled(gameStatus == nil)
                        .help("Add a VR mod to this game")
                }
            } else if let version = target.steamVersion, versionStatus?.isSetUp != true {
                Button("Set Up…") { showSteamVersion = true }
                    .buttonStyle(.borderedProminent)
                    .disabled(versionStatus?.isMacSupported != true)
                    .help("Play the game's \(version.game.platform.title) version through Steam")
            } else {
                Button {
                    model.launch(target)
                } label: {
                    Label("Launch", systemImage: "play.fill")
                }
                .buttonStyle(.borderedProminent)
                .disabled(model.isSwitchingStack || !canLaunch)
            }
        }
    }
}

private struct LaunchHistoryRow: View {
    @Environment(AppModel.self) private var model
    let record: LaunchRecord

    var body: some View {
        HStack(spacing: 10) {
            StatusPill(text: record.phase.title, tone: record.phase.tone)
                .frame(width: 96, alignment: .leading)
            VStack(alignment: .leading, spacing: 2) {
                Text(record.title).font(.callout.weight(.medium))
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if let report = record.crashReport {
                Button("Crash Report") { model.open(report.path) }.buttonStyle(.link)
            }
            if let log = record.logURL {
                Button("Log") { model.open(log.path) }.buttonStyle(.link)
            }
        }
        .padding(.vertical, 6)
        .padding(.horizontal, 8)
    }

    private var detail: String {
        var parts = ["Started \(record.startedAt.formatted(date: .omitted, time: .standard))"]
        if let pid = record.pid { parts.append("pid \(pid)") }
        if let duration = record.duration {
            parts.append("ran \(Duration.seconds(duration).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .abbreviated)))")
        }
        if let exit = record.exit { parts.append(exit.description) }
        if case let .failed(message) = record.phase { parts.append(message) }
        if let client = record.clientName { parts.append("Monado client \"\(client)\"") }
        if let problem = record.monadoProblem { parts.append("Monado: \(problem)") }
        return parts.joined(separator: " · ")
    }
}

extension LaunchRecord.Phase {
    var title: String {
        switch self {
        case .starting: "Starting"
        case .running: "Running"
        case .connected: "Connected"
        case .presenting: "In headset"
        case .stopping: "Stopping"
        case .exited: "Ended"
        case .crashed: "Crashed"
        case .failed: "Failed"
        }
    }

    var tone: Tone {
        switch self {
        case .starting, .stopping: .caution
        case .running: .neutral
        case .connected, .presenting: .good
        case .exited: .inactive
        case .crashed, .failed: .bad
        }
    }
}

extension LaunchIssue.Severity {
    var icon: String {
        switch self {
        case .blocking: "xmark.octagon.fill"
        case .warning: "exclamationmark.triangle.fill"
        case .info: "info.circle"
        }
    }

    var color: Color {
        switch self {
        case .blocking: .red
        case .warning: .orange
        case .info: .secondary
        }
    }
}
