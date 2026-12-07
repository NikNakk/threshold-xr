import Foundation
import Observation
import ThresholdCore

/// The VR catalogue page's data: the catalogue this build ships, the games the user has,
/// and which of them can be played in VR.
@MainActor @Observable
final class VRCatalogueController {
    private(set) var catalogue: VRCatalogue?
    private(set) var implementationsByGame: [String: [VRCatalogue.Implementation]] = [:]
    private(set) var loadError: String?
    /// Installed in macOS Steam.
    private(set) var installed: [OwnedGame] = []
    /// In macOS Steam's library on this Mac, installed or not.
    private(set) var steamLibrary: [OwnedGame] = []
    private(set) var imported: [OwnedGame] = []
    private(set) var matches: [VRCatalogueMatch] = []
    private(set) var isLoading = false
    var importError: String?
    /// Results recorded on this Mac (see `CompatibilityResults`), shown with the catalogue's.
    private(set) var localResults: [CompatibilityRecord] = []

    /// The catalogue as shipped or downloaded, before local results are merged in.
    private var shippedCatalogue: VRCatalogue?
    /// Where the catalogue in use came from.
    private(set) var source: VRCatalogueUpdate.Source?
    private(set) var isCheckingForUpdate = false
    /// The outcome of the last check the user asked for.
    var updateMessage: String?

    private var installedKeys: Set<OwnedGame> = []
    private var libraryKeys: Set<OwnedGame> = []

    /// Whether macOS Steam has this match installed.
    func isInstalled(_ match: VRCatalogueMatch) -> Bool {
        match.owned.contains { installedKeys.contains(OwnedGame(store: $0.store, id: $0.id)) }
    }

    /// Whether this match is in Steam's library on this Mac (installed or not).
    func isInSteamLibrary(_ match: VRCatalogueMatch) -> Bool {
        match.owned.contains { libraryKeys.contains(OwnedGame(store: $0.store, id: $0.id)) }
    }

    /// The match's Steam apps that are in Steam's library on this Mac.
    func steamLibraryAppIDs(_ match: VRCatalogueMatch) -> [UInt32] {
        match.owned.filter { libraryKeys.contains(OwnedGame(store: $0.store, id: $0.id)) }.compactMap { UInt32($0.id) }
    }

    func load(context: DiscoveryContext) async {
        guard !isLoading else { return }
        isLoading = true
        defer { isLoading = false }
        let loaded = await Task.detached(priority: .userInitiated) { () -> Loaded in
            var result = Loaded()
            var source = VRCatalogueUpdate.source(context: context)
            // A download that no longer reads falls back to the app's own copy.
            if case .downloaded(let url, _) = source, (try? VRCatalogue.load(url)) == nil {
                try? VRCatalogueUpdate.useBuiltIn(context: context)
                source = VRCatalogueUpdate.source(context: context)
            }
            result.source = source
            if let source {
                do {
                    result.catalogue = try VRCatalogue.load(source.url)
                } catch {
                    result.error = "The VR catalogue could not be read: \(error.localizedDescription)"
                }
            } else {
                result.error = "This build of Threshold XR does not include the VR catalogue."
            }
            result.installed = GameLibrary.installedSteamGames(context: context)
            result.steamLibrary = GameLibrary.steamLibraryGames(context: context)
            result.imported = GameLibrary.imported(context: context)
            result.localResults = CompatibilityResults.load(context: context)
            return result
        }.value
        shippedCatalogue = loaded.catalogue
        source = loaded.source
        loadError = loaded.error
        installed = loaded.installed
        steamLibrary = loaded.steamLibrary
        imported = loaded.imported
        localResults = loaded.localResults
        applyLocalResults()
    }

    /// Checks GitHub for a newer catalogue and switches to it. An automatic check runs at
    /// most once a day and says nothing when it fails; one the user asks for reports back.
    func checkForUpdate(context: DiscoveryContext, automatic: Bool) async {
        guard !isCheckingForUpdate else { return }
        if automatic {
            // Only a released catalogue is replaced: not an override or a developer's own.
            switch source {
            case .builtIn(_, .some), .downloaded: break
            default: return
            }
            guard VRCatalogueUpdate.isDue(context: context) else { return }
        }
        isCheckingForUpdate = true
        defer { isCheckingForUpdate = false }
        if !automatic { updateMessage = nil }
        do {
            let outcome = try await Task.detached { try await VRCatalogueUpdate.check(context: context) }.value
            switch outcome {
            case .updated(let version):
                await load(context: context)
                if !automatic { updateMessage = "Updated to the catalogue from \(version.day)." }
            case .upToDate(let version):
                if !automatic { updateMessage = "The catalogue is up to date (\(version.day))." }
            }
        } catch {
            if !automatic { updateMessage = error.localizedDescription }
        }
    }

    /// Goes back to the catalogue this version of the app shipped with.
    func useBuiltInCatalogue(context: DiscoveryContext) async {
        do {
            try VRCatalogueUpdate.useBuiltIn(context: context)
            updateMessage = nil
            await load(context: context)
        } catch {
            updateMessage = error.localizedDescription
        }
    }

    /// This Mac's results for one implementation, newest first.
    func localResults(for implementation: VRCatalogue.Implementation) -> [CompatibilityRecord] {
        localResults.filter { $0.implementation == implementation.id }.reversed()
    }

    /// Whether the shipped catalogue already holds this record (it was imported).
    func isInCatalogue(_ record: CompatibilityRecord) -> Bool {
        shippedCatalogue?.compatibility.contains { $0.ref == record.ref } ?? false
    }

    /// Saves a result, replacing `previous` when it is an edit of one with another ID.
    func save(_ record: CompatibilityRecord, replacing previous: CompatibilityRecord?, context: DiscoveryContext) throws {
        try CompatibilityResults.save(record, context: context)
        if let previous, previous.ref != record.ref {
            try CompatibilityResults.delete(previous, context: context)
        }
        localResults.removeAll { $0.ref == record.ref || $0.ref == previous?.ref }
        localResults.append(record)
        localResults.sort { ($0.date, $0.ref) < ($1.date, $1.ref) }
        applyLocalResults()
    }

    func delete(_ record: CompatibilityRecord, context: DiscoveryContext) throws {
        try CompatibilityResults.delete(record, context: context)
        localResults.removeAll { $0.ref == record.ref }
        applyLocalResults()
    }

    private func applyLocalResults() {
        catalogue = shippedCatalogue?.applying(localResults: localResults)
        implementationsByGame = catalogue?.implementationsByGame() ?? [:]
        rematch()
    }

    func importList(from url: URL, context: DiscoveryContext) async {
        importError = nil
        do {
            imported = try await Task.detached { try GameLibrary.importList(from: url, context: context) }.value
            rematch()
        } catch {
            importError = error.localizedDescription
        }
    }

    func forgetImported(context: DiscoveryContext) {
        do {
            try GameLibrary.forgetImported(context: context)
            imported = []
            rematch()
        } catch {
            importError = error.localizedDescription
        }
    }

    private func rematch() {
        installedKeys = Set(installed.map { OwnedGame(store: $0.store, id: $0.id) })
        libraryKeys = Set((installed + steamLibrary).map { OwnedGame(store: $0.store, id: $0.id) })
        matches = catalogue?.matches(installed + steamLibrary + imported) ?? []
    }

    private struct Loaded: Sendable {
        var catalogue: VRCatalogue?
        var error: String?
        var installed: [OwnedGame] = []
        var steamLibrary: [OwnedGame] = []
        var imported: [OwnedGame] = []
        var localResults: [CompatibilityRecord] = []
        var source: VRCatalogueUpdate.Source?
    }
}
