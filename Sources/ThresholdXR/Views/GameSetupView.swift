import SwiftUI
import ThresholdCore

/// Sets up a flat game's VR mod, and what the ways of playing it use.
struct GameSetupView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let setup: GameSetup

    @State private var status: GameSetup.Status?
    @State private var working: String?
    @State private var message: String?
    @State private var confirmRemoval = false

    static let panelSize = NSSize(width: 540, height: 600)
    private var recipe: GameRecipe { setup.recipe }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("\(recipe.name) in VR").font(.title2.bold())
            Text(introduction)
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if let status {
                Form {
                    Section("Setup") {
                        check("Game version", ok: status.isBuildSupported,
                              status.isBuildSupported ? "Tested with this mod" : "Not tested yet (build \(status.build ?? "unknown"))")
                        if !status.isSeparateCopy {
                            check("Windows support", ok: status.isPluginInstalled, status.isPluginInstalled ? "Ready" : "Install it in Set Up Threshold XR")
                            check("NotProton", ok: notProtonProblem(status) == nil, notProtonProblem(status) ?? "Ready")
                        }
                        LabeledContent {
                            HStack {
                                Text(modText(status.mod)).foregroundStyle(.secondary)
                                installButton(status)
                            }
                        } label: { label("VR mod", ok: status.mod == .installed) }
                    }
                    if status.isSeparateCopy {
                        Section {} footer: {
                            Text("VR has its own copy of the game, so Steam's Play always starts it flat. VR and desktop progress are separate: your desktop saves are copied once, when you first install.")
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .multilineTextAlignment(.leading)
                        }
                    } else if status.isInstalled {
                        Section {
                            Picker("Play in Steam starts", selection: Binding(
                                get: { status.state.steamPlay }, set: { choose(steamPlay: $0) }
                            )) {
                                Text("Flat").tag(GamePlayMode.flat)
                                Text("VR").tag(GamePlayMode.vr)
                            }
                            Toggle("Foveated rendering", isOn: Binding(
                                get: { status.state.foveation }, set: { choose(foveation: $0) }
                            ))
                        } header: { Text("Playing") } footer: {
                            Text("Foveated rendering draws the edges of your view in less detail, so the game runs faster. Changes apply the next time the game starts. Anything you set in the game's Steam launch options is used instead.")
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .multilineTextAlignment(.leading)
                        }
                    }
                }
                .formStyle(.grouped)
                .disabled(working != nil)
            } else {
                Spacer()
                if message == nil { ProgressView("Checking the game…").frame(maxWidth: .infinity) }
                Spacer()
            }
            if let working {
                HStack(spacing: 8) { ProgressView().controlSize(.small); Text(working) }.font(.callout)
            } else if let message {
                Text(message).font(.callout).foregroundStyle(.red).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Button("Remove Mod…") { confirmRemoval = true }
                    .disabled(status?.isInstalled != true || working != nil)
                if model.showDeveloperOptions, status.map({ needsFiles($0.mod) }) == true {
                    Button("Use Local Files…", action: chooseFiles)
                        .help("Install from a folder holding the mod's files. They must be the exact version tested.")
                        .disabled(working != nil)
                }
                Spacer()
                Button("Open in Steam") {
                    if let url = URL(string: "steam://nav/games/details/\(recipe.steamAppID)") { NSWorkspace.shared.open(url) }
                }
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction).disabled(working != nil)
            }
        }
        .padding(20)
        .frame(width: Self.panelSize.width, height: Self.panelSize.height)
        .task { await load() }
        .confirmationDialog("Remove \(recipe.mod.name) from \(recipe.name)?", isPresented: $confirmRemoval) {
            Button("Remove", role: .destructive) { run("Removing the mod…") { try $0.remove() } }
        } message: {
            Text(recipe.macCopy == nil
                 ? "The game goes back to how Steam installed it. Your saves and the mod's own settings are kept."
                 : "This deletes the VR copy of the game. Your Steam copy isn't touched, and your VR saves are kept.")
        }
    }

    private var introduction: String {
        let about = "\(recipe.mod.name) is an unofficial VR mod for \(recipe.name). "
        return about + (recipe.macCopy == nil
            ? "Threshold XR adds it to your copy of the game and fills in the settings we tested. Your saves and Steam launch options stay as they are."
            : "Threshold XR makes a separate VR copy of the game beside yours, with the settings we tested. Your Steam copy isn't changed.")
    }

    private func notProtonProblem(_ status: GameSetup.Status) -> String? {
        if let problem = status.notProtonProblem { return problem }
        if let tool = status.otherTool { return "Steam uses \(tool). Choose NotProton in the game's Compatibility settings" }
        return status.isTurnedOffInSteam ? "Threshold XR is turned off in the game's Compatibility settings" : nil
    }

    private func label(_ title: String, ok: Bool) -> some View {
        Label { Text(title) } icon: {
            Image(systemName: ok ? "checkmark.circle.fill" : "exclamationmark.circle.fill").foregroundStyle(ok ? .green : .orange)
        }
    }

    private func check(_ title: String, ok: Bool, _ detail: String) -> some View {
        LabeledContent { Text(detail).multilineTextAlignment(.trailing) } label: { label(title, ok: ok) }
    }

    private func modText(_ mod: GameSetup.ModStatus) -> String {
        switch mod {
        case .notInstalled: "Not installed"
        case .installed: "\(recipe.mod.name) \(recipe.mod.version)"
        case let .updateAvailable(version): "\(version) installed, \(recipe.mod.version) available"
        case let .needsRepair(files): "Missing or changed: \(files.joined(separator: ", "))"
        case let .blocked(files): "Another mod is using \(files.joined(separator: ", "))"
        }
    }

    private func needsFiles(_ mod: GameSetup.ModStatus) -> Bool {
        switch mod {
        case .installed, .blocked: false
        case .notInstalled, .updateAvailable, .needsRepair: true
        }
    }

    @ViewBuilder private func installButton(_ status: GameSetup.Status) -> some View {
        let title: String? = switch status.mod {
        case .notInstalled: "Install"
        case .updateAvailable: "Update"
        case .needsRepair: "Repair"
        case .installed, .blocked: nil
        }
        if let title {
            Button(title) { run("Downloading and checking the mod…") { try await $0.install() } }
                .disabled(!status.isBuildSupported || !status.isPluginInstalled)
        }
    }

    private func chooseFiles() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.message = "Choose the folder holding \(recipe.mod.files.map(\.path).joined(separator: " and "))."
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        run("Checking the mod…") { try await $0.install(localFiles: folder) }
    }

    private func choose(steamPlay: GamePlayMode? = nil, foveation: Bool? = nil) {
        run("Saving…") { try $0.choose(steamPlay: steamPlay, foveation: foveation) }
    }

    private func run(_ title: String, _ action: @escaping @Sendable (GameSetup) async throws -> Void) {
        guard working == nil else { return }
        working = title
        message = nil
        let setup = setup
        Task {
            do { try await Task.detached { try await action(setup) }.value } catch { message = error.localizedDescription }
            await load()
            await model.discoverComponents()
            working = nil
        }
    }

    private func load() async {
        let setup = setup
        do { status = try await Task.detached { try setup.status() }.value } catch { message = error.localizedDescription }
    }
}
