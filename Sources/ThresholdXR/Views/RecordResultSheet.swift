import AppKit
import SwiftUI
import ThresholdCore

/// What a Record Result sheet is for.
struct RecordingTarget: Identifiable {
    let game: VRCatalogue.Game
    let implementation: VRCatalogue.Implementation
    var id: String { implementation.id }
}

/// Records how one VR route ran, as a compatibility record in the catalogue's format.
/// It is saved on this Mac and shows on the catalogue page at once; publishing it is a
/// separate, reviewed step (`vrcat.py import-results`), so nothing here is sent anywhere.
struct RecordResultSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let target: RecordingTarget

    @AppStorage("vrResultHeadset") private var headset = ""
    @State private var route = "notproton"
    @State private var status: VRCatalogue.Status = .playable
    @State private var played = Date()
    @State private var minutes = ""
    @State private var foveation = ""
    @State private var problems = ""
    @State private var notes = ""
    /// The local result being updated, if any.
    @State private var editing: CompatibilityRecord?
    @State private var error: String?
    @State private var confirmDelete = false

    private var controller: VRCatalogueController { model.vrCatalogue }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text(editing == nil ? "Record Result" : "Update Your Result").font(.title3.weight(.semibold))
                Text("\(target.game.name) · \(target.implementation.name)").foregroundStyle(.secondary)
            }
            .padding([.horizontal, .top], 20)

            Form {
                Section {
                    Picker("Route", selection: $route) {
                        ForEach(CompatibilityRecord.routes, id: \.self) { route in
                            Text(VRCatalogue.routeTitle(route)).tag(route)
                        }
                    }
                    if let editing {
                        LabeledContent("Updating") {
                            HStack {
                                Text("Your result from \(editing.date)").foregroundStyle(.secondary)
                                Button("Record a New Run Instead") { startNew() }.controlSize(.small)
                            }
                        }
                    } else if let previous = catalogueResult {
                        LabeledContent("Catalogue") {
                            Text("\(previous.status.title) on \(previous.date)").foregroundStyle(.secondary)
                        }
                    }
                    Picker("Result", selection: $status) {
                        ForEach(CompatibilityRecord.recordableStatuses, id: \.self) { status in
                            Text(status.title).tag(status)
                        }
                    }
                    Text(definition(status))
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    DatePicker("Played on", selection: $played, in: ...Date(), displayedComponents: .date)
                    TextField("Session length (minutes)", text: $minutes, prompt: Text("Optional"))
                }
                Section {
                    TextField("Headset", text: $headset, prompt: Text("Optional, such as Apple Vision Pro"))
                    Picker("Foveation", selection: $foveation) {
                        Text("Not recorded").tag("")
                        Text("Off").tag("off")
                        Text("Fixed").tag("fixed")
                        Text("Eye-tracked").tag("eye-tracked")
                    }
                }
                Section {
                    TextField("Problems", text: $problems, prompt: Text("One per line, such as low frame rate in large areas"), axis: .vertical)
                        .lineLimit(3...6)
                    TextField("Notes", text: $notes, prompt: Text("Optional: settings, workarounds, what you played"), axis: .vertical)
                        .lineLimit(2...5)
                } footer: {
                    Text("Saved on this Mac, in the catalogue's own format, and shown on this page straight away. To add it to the catalogue for everyone, import it with vrcat.py import-results and open a pull request (see docs/vr-catalogue.md).")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .formStyle(.grouped)

            if let error {
                Label(error, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
                    .padding(.horizontal, 20)
            }

            HStack {
                Button("Show Results in Finder") { revealFolder() }
                if editing != nil {
                    Button("Delete…", role: .destructive) { confirmDelete = true }
                }
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(editing == nil ? "Save" : "Update") { save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!minutesAreValid)
            }
            .padding(20)
        }
        .frame(width: 560)
        .onAppear(perform: prepare)
        .onChange(of: route) { _, _ in loadForRoute() }
        .confirmationDialog("Delete your result from \(editing?.date ?? "")?", isPresented: $confirmDelete) {
            Button("Delete", role: .destructive) { deleteEditing() }
        } message: {
            Text("This removes it from this Mac. Results already in the catalogue are not affected.")
        }
    }

    /// The catalogue's own result for the chosen route, before local results.
    private var catalogueResult: VRCatalogue.Implementation.Result? {
        target.implementation.txr?.first { $0.route == route && !$0.isLocal }
    }

    private var minutesAreValid: Bool {
        let text = minutes.trimmingCharacters(in: .whitespaces)
        return text.isEmpty || (Double(text).map { $0 >= 0 } ?? false)
    }

    private func definition(_ status: VRCatalogue.Status) -> String {
        switch status {
        case .blocked: "Can't start or reach the game, for a known reason. Say why under Problems."
        case .launches: "The game starts, but there's no VR session yet, or VR wasn't confirmed in a headset."
        case .vrFunctional: "Stereo VR with head tracking in a headset, but with notable problems, such as poor performance or broken controls."
        case .playable: "Played in a headset for a meaningful session without serious problems."
        case .verified: "Playable, and recorded as hardware evidence for a release stack."
        case .untested: ""
        }
    }

    private func prepare() {
        let existing = controller.localResults(for: target.implementation)
        route = existing.first?.route
            ?? CompatibilityResults.suggestedRoute(game: target.game, implementation: target.implementation, context: model.context)
        loadForRoute()
    }

    /// Loads this Mac's latest result for the route to update it, else starts a new one.
    private func loadForRoute() {
        if let latest = controller.localResults(for: target.implementation).first(where: { $0.route == route && !controller.isInCatalogue($0) }) {
            load(latest)
        } else {
            startNew()
        }
    }

    private func load(_ record: CompatibilityRecord) {
        editing = record
        status = record.status
        played = Self.date(record.date) ?? Date()
        minutes = record.durationSeconds.map { String(format: "%g", ($0 / 60).rounded()) } ?? ""
        if let model = record.environment?.headset?.model { headset = model }
        foveation = record.environment?.foveation?.mode ?? ""
        problems = (record.issues ?? []).map(\.summary).joined(separator: "\n")
        notes = record.notes ?? ""
    }

    private func startNew() {
        editing = nil
        status = catalogueResult.map { max($0.status, .launches) } ?? .playable
        played = Date()
        minutes = ""
        problems = ""
        notes = ""
    }

    private func save() {
        error = nil
        let today = CompatibilityRecord.day(Date())
        let day = CompatibilityRecord.day(played)
        let text = { (value: String) -> String? in
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        let issues = problems.split(whereSeparator: \.isNewline).compactMap { text(String($0)) }.map(CompatibilityRecord.Issue.init)
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        let appVersion = [version, build.map { "(\($0))" }].compactMap { $0 }.joined(separator: " ")
        let record = CompatibilityRecord(
            id: CompatibilityRecord.makeID(date: day, route: route, implementation: target.implementation.id),
            game: target.game.id,
            edition: target.implementation.editions?.count == 1 ? target.implementation.editions?.first : nil,
            implementation: target.implementation.id,
            status: status,
            recorded: today,
            observed: day,
            durationSeconds: text(minutes).flatMap(Double.init).map { $0 * 60 },
            route: route,
            environment: .init(
                thresholdXR: appVersion.isEmpty ? nil : .init(version: appVersion),
                macos: CompatibilityResults.macOSVersion(),
                mac: CompatibilityResults.macModel(),
                headset: text(headset).map { .init(model: $0) },
                foveation: foveation.isEmpty ? nil : .init(mode: foveation)),
            issues: issues.isEmpty ? nil : issues,
            evidence: [.init(kind: "report", ref: "Threshold XR app",
                             note: "Recorded in Threshold XR\(appVersion.isEmpty ? "" : " \(appVersion)") on \(today).")],
            notes: text(notes))
        if editing?.ref != record.ref,
           controller.localResults.contains(where: { $0.ref == record.ref }) {
            error = "You already have a result for \(VRCatalogue.routeTitle(route)) on \(day). Update that one instead."
            return
        }
        do {
            try controller.save(record, replacing: editing, context: model.context)
            dismiss()
        } catch {
            self.error = "The result could not be saved: \(error.localizedDescription)"
        }
    }

    private func deleteEditing() {
        guard let editing else { return }
        do {
            try controller.delete(editing, context: model.context)
            dismiss()
        } catch {
            self.error = "The result could not be deleted: \(error.localizedDescription)"
        }
    }

    private func revealFolder() {
        let folder = CompatibilityResults.folder(context: model.context)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        if let editing {
            NSWorkspace.shared.activateFileViewerSelecting([CompatibilityResults.url(for: editing, context: model.context)])
        } else {
            NSWorkspace.shared.open(folder)
        }
    }

    private static func date(_ day: String) -> Date? {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.date(from: day)
    }
}
