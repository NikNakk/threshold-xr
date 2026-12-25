import SwiftUI
import ThresholdCore

/// Sets Steam up to play a game's Linux or Android version, and looks after its saves.
struct SteamVersionView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let setup: SteamVersionSetup

    @State private var status: SteamVersionSetup.Status?
    @State private var saves: SteamVersionSetup.Saves?
    @State private var chosen: SteamVersionSetup.Saves.Backup.ID?
    @State private var working: String?
    @State private var message: String?
    @State private var confirmSetup = false
    @State private var confirmRemoval = false
    @State private var confirmRestore = false

    static let panelSize = NSSize(width: 540, height: 620)
    private var game: SteamVersionGame { setup.game }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("\(game.name) on your Mac").font(.title2.bold())
            Text("\(game.name) has no Mac version, but its \(game.platform.title) version runs well with Threshold XR. Steam downloads it, keeps it up to date and starts it from its own Play button.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if let status {
                Form {
                    Section("Setup") {
                        check("VR files", ok: status.isRuntimeReady, status.isRuntimeReady ? "Ready" : "Install the latest in Set Up Threshold XR")
                        if game.supportLibraries != nil {
                            check("Support libraries", ok: status.hasLibraries, status.hasLibraries ? "Installed" : "Downloaded during setup")
                        }
                        let steam = status.isToolInstalled && status.isChosen
                        check("Steam", ok: steam, steam ? "Uses Threshold XR for this game" : "Not set up yet")
                        check("Game", ok: status.download == .ready, downloadText(status))
                        if model.showDeveloperOptions, let runner = status.developmentRunner {
                            LabeledContent("Development runner") { Text(runner).font(.caption.monospaced()).textSelection(.enabled) }
                        }
                    }
                    if let saves { savesSection(saves) }
                }
                .formStyle(.grouped)
                .disabled(working != nil)
            } else {
                Spacer()
                ProgressView("Checking the game…").frame(maxWidth: .infinity)
                Spacer()
            }
            if let working {
                HStack(spacing: 8) { ProgressView().controlSize(.small); Text(working) }.font(.callout)
            } else if let message {
                Text(message).font(.callout).foregroundStyle(.red).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                if status?.isChosen == true {
                    Button("Stop Using…") { confirmRemoval = true }.disabled(working != nil)
                        .help("Go back to what Steam used for this game before")
                }
                Spacer()
                if let status, status.isSetUp {
                    Button("Open in Steam", action: openInSteam)
                }
                Button("Done") { dismiss() }.disabled(working != nil)
                if let status, !status.isSetUp {
                    Button("Set Up") { confirmSetup = true }
                        .buttonStyle(.borderedProminent)
                        .disabled(!status.isRuntimeReady || working != nil)
                }
            }
        }
        .padding(20)
        .frame(width: Self.panelSize.width, height: Self.panelSize.height)
        .task { await load() }
        .confirmationDialog("Set up \(game.name)?", isPresented: $confirmSetup) {
            Button("Set Up") { run("Setting up…") { try await $0.setUp(progress: $1) } }
        } message: {
            Text("If Steam is open, it will quit and open again. Let any downloads finish first.")
        }
        .confirmationDialog("Stop using Threshold XR for \(game.name)?", isPresented: $confirmRemoval) {
            Button("Stop Using", role: .destructive) { run("Changing Steam's settings…") { try await $0.remove(progress: $1) } }
        } message: {
            Text("Steam goes back to what it used before, and will quit and open again if it is open. The game, your saves and their backups stay.")
        }
        .confirmationDialog("Go back to this save?", isPresented: $confirmRestore) {
            Button("Restore") {
                guard let saves, let backup = saves.backups.first(where: { $0.id == chosen }) else { return }
                run("Restoring the save…") { setup, _ in try await setup.restore(backup, from: saves) }
            }
        } message: {
            Text("Your save as it is now is backed up first, so you can change your mind.")
        }
    }

    @ViewBuilder private func savesSection(_ saves: SteamVersionSetup.Saves) -> some View {
        Section {
            if saves.backups.isEmpty {
                Text("The first backup is made when you play.").foregroundStyle(.secondary)
            } else {
                HStack {
                    Picker("Backups", selection: $chosen) {
                        ForEach(saves.backups) { backup in
                            Text(backup.time.formatted(date: .abbreviated, time: .shortened)).tag(Optional(backup.id))
                        }
                    }
                    Button("Restore…") { confirmRestore = true }.disabled(chosen == nil)
                }
            }
            Toggle("Keep backups in iCloud Drive too", isOn: Binding(
                get: { saves.usesICloud },
                set: { isOn in run(isOn ? "Turning on iCloud Drive…" : "Turning off iCloud Drive…") { setup, _ in try await setup.setICloud(isOn) } }
            ))
        } header: { Text("Saves") } footer: {
            Text("Steam doesn't sync this version's saves on a Mac, so Threshold XR backs them up before and after you play. iCloud Drive lets you carry on from another Mac, and applies to every Android game here.")
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .multilineTextAlignment(.leading)
        }
    }

    private func check(_ title: String, ok: Bool, _ detail: String) -> some View {
        LabeledContent { Text(detail).multilineTextAlignment(.trailing) } label: {
            Label { Text(title) } icon: {
                Image(systemName: ok ? "checkmark.circle.fill" : "exclamationmark.circle.fill").foregroundStyle(ok ? .green : .orange)
            }
        }
    }

    private func downloadText(_ status: SteamVersionSetup.Status) -> String {
        switch status.download {
        case .ready: "Installed"
        case .downloading: "Steam is downloading it"
        case .notInstalled: status.isSetUp ? "Choose Install in Steam" : "Installed from Steam after setup"
        case .otherVersion: status.isSetUp ? "Choose Update or Play in Steam to download it" : "Steam has another version, and replaces it after setup"
        }
    }

    private func openInSteam() {
        if let url = URL(string: "steam://nav/games/details/\(game.steamAppID)") { NSWorkspace.shared.open(url) }
    }

    private func run(_ title: String,
                     _ action: @escaping @Sendable (SteamVersionSetup, @escaping @Sendable (String) -> Void) async throws -> Void) {
        guard working == nil else { return }
        working = title
        message = nil
        let setup = setup
        Task {
            let show: @Sendable (String) -> Void = { text in Task { @MainActor in if working != nil { working = text } } }
            do { try await Task.detached { try await action(setup, show) }.value } catch { message = error.localizedDescription }
            await load()
            await model.discoverComponents()
            working = nil
        }
    }

    private func load() async {
        let setup = setup
        status = await Task.detached { setup.status() }.value
        do { saves = try await setup.saves() } catch { if message == nil { message = "The saves could not be listed: \(error.localizedDescription)" } }
        if saves?.backups.contains(where: { $0.id == chosen }) != true { chosen = saves?.backups.first?.id }
    }
}
