import SwiftUI
import ThresholdCore

struct ComponentLogView: View {
    let output: String
    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                Text(output).font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                Color.clear.frame(height: 1).id("end")
            }
            .onChange(of: output, initial: true) { proxy.scrollTo("end") }
            .padding(8).frame(height: 112).background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
        }
    }
}

private typealias Native = LocalBuildOverrides.Component
private typealias Windows = NotProtonComponentStore.Role

private enum BuildSlot: Hashable {
    case native(Native), windows(Windows)

    var title: String {
        switch self {
        case .native(let key): key.title
        case .windows(let role): role.title
        }
    }
}

private struct FolderReview: Identifiable {
    let id = UUID()
    let root: URL
    let rows: [(slot: BuildSlot, choices: [URL])]
    init(root: URL, found: LocalBuildFolder) {
        self.root = root
        let native = Native.allCases.compactMap { key in found.native[key].map { (BuildSlot.native(key), $0) } }
        let windows = Windows.allCases.compactMap { role in found.windows[role].map { (BuildSlot.windows(role), $0) } }
        rows = native + windows
    }
}

private struct ReviewBuildsView: View {
    let review: FolderReview
    let pluginInstalled: Bool
    let accept: ([BuildSlot: URL]) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var selected: [BuildSlot: URL] = [:]
    @State private var skipped: Set<BuildSlot> = []

    private func label(_ url: URL) -> String {
        url.path.replacingOccurrences(of: review.root.path + "/", with: "")
            .replacingOccurrences(of: FileManager.default.homeDirectoryForCurrentUser.path + "/", with: "~/")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Review builds in \(review.root.lastPathComponent)").font(.title2.bold())
            Text("Choose one match per component or skip it to keep your current choice. Nothing changes until you apply.")
                .foregroundStyle(.secondary)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(review.rows, id: \.slot) { row in
                        let slot = row.slot
                        let windows = if case .windows = slot { true } else { false }
                        Text("\(windows ? "NotProton" : "macOS") · \(slot.title)").font(.headline)
                        if windows && !pluginInstalled {
                            Text("Install the NotProton plugin to use this component.").foregroundStyle(.secondary)
                        } else {
                            Picker(slot.title, selection: Binding(
                                get: { skipped.contains(slot) ? "skip" : selected[slot]?.path ?? "" },
                                set: { path in
                                    selected[slot] = row.choices.first { $0.path == path }
                                    if path == "skip" { skipped.insert(slot) } else { skipped.remove(slot) }
                                })) {
                                if row.choices.count > 1 { Text("Choose from \(row.choices.count) matches…").tag("") }
                                Text("Skip").tag("skip")
                                ForEach(row.choices, id: \.path) { url in
                                    Text(label(url)).tag(url.path)
                                }
                            }.labelsHidden().frame(maxWidth: .infinity, alignment: .leading)
                            if let url = selected[slot] {
                                Text(url.path).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                            }
                        }
                        Divider()
                    }
                }.padding(6)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Use Selected Builds") { accept(selected); dismiss() }
                    .disabled(selected.isEmpty || selected.count + skipped.count != review.rows.count)
                    .keyboardShortcut(.defaultAction)
            }
        }.padding(20).frame(width: 700, height: 500)
        .onAppear {
            for row in review.rows {
                if case .windows = row.slot, !pluginInstalled { skipped.insert(row.slot) }
                else if row.choices.count == 1 { selected[row.slot] = row.choices.first }
            }
        }
    }
}

struct LocalBuildOverridesView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var draft: [Native: URL] = [:]
    @State private var windows: [Windows: URL] = [:]
    @State private var candidates: [Native: [URL]] = [:]
    @State private var versions: [NotProtonComponentStore.Version] = []
    @State private var review: FolderReview?
    @State private var scanning = false
    @State private var message: String?
    @State private var showWindows = false
    @State private var touchedWindows = false

    private var saved: [Native: URL] { model.localBuildOverrides?.paths ?? [:] }
    private var savedWindows: [Windows: URL] { model.localBuildOverrides?.windows ?? [:] }
    private var changesService: Bool {
        draft[.monado] != saved[.monado] || draft[.kosmickrisp] != saved[.kosmickrisp]
    }
    private var busy: Bool { scanning || model.isSwitchingStack }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Local Build Overrides").font(.title2.bold())
                Spacer()
                Button("Scan Build Folder…", systemImage: "folder.badge.plus", action: scan)
                    .disabled(model.localBuildOverrides == nil)
            }
            if let selection = model.localBuildOverrides {
                LabeledContent("Base stack", value: SetupChecklist.friendlyStackName(selection.baseID))
                if model.stackActivationStatus?.xrizerCheckout != nil {
                    Button("Restore Previous xrizer") {
                        Task {
                            message = await model.restoreXrizer()
                            draft = saved
                            windows = savedWindows
                        }
                    }
                    .help("Undo the previous xrizer builder’s choices for macOS and NotProton.")
                    .disabled(draft != saved || windows != savedWindows)
                }
                Picker("Platform", selection: $showWindows) {
                    Text("macOS (\(draft.count))").tag(false)
                    Text("Windows · NotProton (\(windows.count))").tag(true)
                }.pickerStyle(.segmented).labelsHidden()
                Text(showWindows
                     ? "Choose a registered version, component folder or binary. Reapply after rebuilding to refresh the plugin copy."
                     : "Native paths stay live. Scan a folder to find related macOS and Windows builds together.")
                    .foregroundStyle(.secondary)
                Form {
                    if showWindows {
                        if !model.windowsPluginInstalled {
                            Text("Install your stack’s NotProton plugin first in Set Up Windows Games.")
                        }
                        ForEach(Windows.allCases) { role in
                            row(.windows(role), url: windows[role]).disabled(!model.windowsPluginInstalled)
                        }
                    } else {
                        ForEach(Native.allCases, id: \.self) { key in row(.native(key), url: draft[key]) }
                    }
                }.formStyle(.grouped)
                if changesService {
                    Text("Changing Monado or KosmicKrisp can interrupt XR sessions. Windows clients must match the service.")
                        .font(.callout).foregroundStyle(.secondary)
                }
            } else {
                Text("Activate a native stack in Components first.").foregroundStyle(.secondary)
            }
            if let message { Text(message).textSelection(.enabled) }
            if !model.componentLog.isEmpty { ComponentLogView(output: model.componentLog) }
            HStack {
                if !draft.isEmpty || !windows.isEmpty {
                    Button("Restore All") { draft.removeAll(); windows.removeAll(); message = nil }
                }
                Spacer()
                if busy { ProgressView(scanning ? "Scanning…" : "Applying…").controlSize(.small) }
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(draft == saved && windows == savedWindows && !windows.isEmpty ? "Reapply Windows Builds" : "Apply Changes") {
                    let paths = draft
                    let choices = windows != savedWindows || (!windows.isEmpty && (touchedWindows || draft == saved || changesService)) ? windows : nil
                    message = nil
                    Task {
                        message = await model.applyLocalBuildOverrides(paths, windows: choices)
                        if message != nil {
                            touchedWindows = false
                            draft = saved
                            windows = savedWindows
                        }
                    }
                }.buttonStyle(.borderedProminent)
                    .disabled((draft == saved && windows.isEmpty && savedWindows.isEmpty) || model.busyAction != nil)
            }
        }
        .padding(18).frame(width: 780, height: 660)
        .disabled(busy)
        .interactiveDismissDisabled(busy)
        .onAppear {
            model.refreshStackActivation()
            draft = saved
            windows = savedWindows
            model.componentLog = ""
        }
        .task {
            let context = model.context
            candidates = await Task.detached { LocalBuildOverrides.candidates(in: context) }.value
            versions = (try? await NotProtonComponentStore(context: context).versions()) ?? []
        }
        .sheet(item: $review) { review in
            ReviewBuildsView(review: review, pluginInstalled: model.windowsPluginInstalled) { selection in
                for (slot, url) in selection { set(slot, url) }
                message = "\(selection.count) choices staged. Review both tabs and apply when ready."
            }
        }
        .alert(item: Binding(get: { model.stackActivationError }, set: { model.stackActivationError = $0 })) { error in
            Alert(title: Text(error.title), message: Text(error.message), dismissButton: .default(Text("OK")))
        }
    }

    private func set(_ slot: BuildSlot, _ url: URL?) {
        message = nil
        model.componentLog = ""
        switch slot {
        case .native(let key): draft[key] = url
        case .windows(let key):
            touchedWindows = true
            windows[key] = url
        }
    }

    private func row(_ slot: BuildSlot, url: URL?) -> some View {
        LabeledContent {
            HStack {
                switch slot {
                case .native(let key):
                    if let builds = candidates[key] {
                        Menu("Local Builds (\(builds.count))") {
                            ForEach(builds, id: \.path) { path in
                                Button(path.path.replacingOccurrences(of: model.context.workspaceRoot.path + "/", with: "")) {
                                    set(slot, path)
                                }
                            }
                        }.fixedSize()
                    }
                case .windows(let role):
                    let options = versions.filter { $0.role == role }
                    if !options.isEmpty {
                        Menu("Versions") {
                            ForEach(options) { version in
                                Button("\(version.label) · \(version.id.prefix(8))") {
                                    set(slot, NotProtonComponentStore(context: model.context).payload(for: version))
                                }
                            }
                        }.fixedSize()
                    }
                }
                Button(url == nil ? "Choose Build…" : "Change…") { choose(slot, url) }
                if url != nil { Button("Restore") { set(slot, nil) } }
            }
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                Text(slot.title)
                if let url {
                    if case .windows(let role) = slot, let version = versions.first(where: {
                        $0.role == role && $0.id == url.deletingLastPathComponent().lastPathComponent
                    }) {
                        Text("\(version.label) · \(version.id.prefix(8))").foregroundStyle(.secondary).help(url.path)
                    } else {
                        PathText(path: url.path, exists: FileProbe.exists(url)).help(url.path)
                    }
                } else { Text("Base build").foregroundStyle(.secondary) }
            }
        }
    }

    private func choose(_ slot: BuildSlot, _ current: URL?) {
        let panel = NSOpenPanel()
        switch slot {
        case .native(let component):
            panel.canChooseDirectories = component.choosesDirectory
            panel.canChooseFiles = !component.choosesDirectory
            panel.message = component.prompt
        case .windows(let role):
            panel.canChooseDirectories = true
            panel.canChooseFiles = true
            panel.message = role.buildPrompt
        }
        panel.directoryURL = current?.deletingLastPathComponent() ?? model.context.workspaceRoot
        if panel.runModal() == .OK { set(slot, panel.url) }
    }

    private func scan() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.directoryURL = model.context.workspaceRoot
        guard panel.runModal() == .OK, let root = panel.url else { return }
        scanning = true
        message = nil
        model.componentLog = ""
        Task {
            defer { scanning = false }
            do {
                let result = FolderReview(root: root, found: try await LocalBuildFolder.scan(root, context: model.context))
                if result.rows.isEmpty { message = "No supported builds found in \(root.path)." }
                else { review = result }
            } catch { model.stackActivationError = UserFacingError("Could not scan builds", error) }
        }
    }
}
