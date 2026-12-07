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
            if let url = VRCatalogue.bundledURL(context: context) {
                do {
                    let catalogue = try VRCatalogue.load(url)
                    result.catalogue = catalogue
                    result.byGame = catalogue.implementationsByGame()
                } catch {
                    result.error = "The VR catalogue could not be read: \(error.localizedDescription)"
                }
            } else {
                result.error = "This build of Threshold XR does not include the VR catalogue."
            }
            result.installed = GameLibrary.installedSteamGames(context: context)
            result.steamLibrary = GameLibrary.steamLibraryGames(context: context)
            result.imported = GameLibrary.imported(context: context)
            return result
        }.value
        catalogue = loaded.catalogue
        implementationsByGame = loaded.byGame
        loadError = loaded.error
        installed = loaded.installed
        steamLibrary = loaded.steamLibrary
        imported = loaded.imported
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
        var byGame: [String: [VRCatalogue.Implementation]] = [:]
        var error: String?
        var installed: [OwnedGame] = []
        var steamLibrary: [OwnedGame] = []
        var imported: [OwnedGame] = []
    }
}
