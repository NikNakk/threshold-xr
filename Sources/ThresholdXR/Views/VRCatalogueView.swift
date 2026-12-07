import AppKit
import SwiftUI
import ThresholdCore
import UniformTypeIdentifiers

/// Games that can be played in VR and how, matched against the user's games, with what
/// Threshold XR has run. Threshold XR does not install mods: each route links to its
/// project's own page.
struct VRCatalogueView: View {
    @Environment(AppModel.self) private var model
    @Binding var selection: SidebarItem
    @State private var search = ""
    @State private var kind: VRCatalogue.Kind?
    @State private var testedOnly = false
    @SceneStorage("vrCatalogueInstalledOnly") private var installedOnly = false
    @SceneStorage("vrCataloguePage") private var page: Page = .yours
    @State private var recording: RecordingTarget?
    @AppStorage("vrCatalogueAutoUpdate") private var autoUpdate = true

    /// Your games and the whole catalogue are separate views, so a catalogue game is
    /// never shown where it could be read as one of yours.
    private enum Page: String, Hashable { case yours, all }

    private var controller: VRCatalogueController { model.vrCatalogue }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Text("Games that can be played in VR, the ways to do it, and what Threshold XR has run. Threshold XR doesn't install mods: each one links to its project's own page, which explains how to set it up.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if let error = controller.loadError {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                }
                if controller.catalogue != nil {
                    Picker("Show", selection: $page) {
                        Text("Your Games (\(controller.matches.count))").tag(Page.yours)
                        Text("All Games (\(catalogueGameCount))").tag(Page.all)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                    switch page {
                    case .yours: yourGames
                    case .all: browse
                    }
                    sources
                } else if controller.isLoading {
                    ProgressView().controlSize(.small)
                }
            }
            .padding(24)
            .frame(maxWidth: 960, alignment: .leading)
        }
        .task {
            if controller.catalogue == nil { await controller.load(context: model.context) }
            if autoUpdate { await controller.checkForUpdate(context: model.context, automatic: true) }
        }
        .toolbar {
            ToolbarItem {
                Button {
                    Task { await controller.load(context: model.context) }
                } label: {
                    Label("Reload", systemImage: "arrow.clockwise")
                }
                .help("Read the installed Steam games and the imported list again")
                .disabled(controller.isLoading)
            }
        }
        .alert("Game list", isPresented: Binding(get: { controller.importError != nil },
                                                 set: { if !$0 { controller.importError = nil } })) {
            Button("OK") { controller.importError = nil }
        } message: { Text(controller.importError ?? "") }
        .sheet(item: $recording) { target in
            RecordResultSheet(target: target)
        }
    }

    // MARK: Your games

    private var yourGames: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                Text(librarySummary)
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    searchField
                    Toggle("Installed only", isOn: $installedOnly)
                    Spacer()
                    Button("Import Game List…", systemImage: "square.and.arrow.down") { chooseList() }
                        .help("For games bought elsewhere, or a Steam account not signed in on this Mac: a Steam library export, or a threshold-xr/game-library-1 list for GOG, Epic and other stores. Only store, ID and name are kept.")
                    if !controller.imported.isEmpty {
                        Button("Forget Imported List") { controller.forgetImported(context: model.context) }
                    }
                }
                let matches = (installedOnly ? controller.matches.filter(controller.isInstalled) : controller.matches)
                    .filter { search.isEmpty || $0.game.name.localizedStandardContains(search.trimmingCharacters(in: .whitespaces)) }
                if matches.isEmpty {
                    Text(controller.steamLibrary.isEmpty && controller.installed.isEmpty && controller.imported.isEmpty
                         ? "No games found. Open Steam on this Mac and sign in so it lists your library, or import a list of the games you have."
                         : installedOnly ? "None of your installed games are in the catalogue yet." : "None of your games are in the catalogue yet.")
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 4)
                } else {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(matches) { match in
                            Divider()
                            CatalogueGameCard(
                                game: match.game,
                                implementations: match.implementations,
                                otherEditions: match.otherEditions,
                                ownership: ownership(match),
                                links: links(match.game, match),
                                record: { recording = RecordingTarget(game: match.game, implementation: $0) }
                            )
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(4)
        }
    }

    private var librarySummary: String {
        let library = Set((controller.steamLibrary + controller.installed).map(\.id)).count
        var checked = library == 0 ? "Steam's library on this Mac is empty or has not been opened yet"
            : "Checked the \(library) games in Steam's library on this Mac"
        if !controller.imported.isEmpty { checked += " and \(controller.imported.count) from your imported list" }
        var parts = ["\(controller.matches.count) of your games can be played in VR.", checked + "."]
        parts.append("Steam's library is read from Steam's own files: no sign-in, key or export is needed, and nothing leaves this Mac. Games bought on GOG, Epic or another store can be added with Import Game List.")
        return parts.joined(separator: " ")
    }

    private func ownership(_ match: VRCatalogueMatch) -> String {
        let others = Set(match.owned.map(\.store)).subtracting(["steam"]).sorted().map(storeTitle)
        var parts: [String] = []
        if controller.isInstalled(match) { parts.append("Installed in Steam") }
        else if controller.isInSteamLibrary(match) { parts.append("In your Steam library") }
        else if match.owned.contains(where: { $0.store == "steam" }) { parts.append("Steam, from your list") }
        parts += others
        return parts.joined(separator: " · ")
    }

    /// The image and the places a game can be opened: its row in Applications when
    /// Threshold XR can start it, and its page in Steam's library when it is there.
    private func links(_ game: VRCatalogue.Game, _ match: VRCatalogueMatch?) -> GameLinks {
        let library = match.map(controller.steamLibraryAppIDs) ?? []
        let catalogueIDs = game.isResolved
            ? game.editions.flatMap { $0.stores["steam"] ?? [] }.compactMap(UInt32.init) : []
        let application = library.isEmpty ? nil : model.applicationTarget(steamAppIDs: library + catalogueIDs)
        return GameLinks(
            imageAppID: library.first ?? catalogueIDs.first,
            application: application.map { target in {
                model.applicationToReveal = target.id
                selection = .applicationsFrom(target.source)
            } },
            steamLibrary: library.first.map { appID in {
                if let url = URL(string: "steam://nav/games/details/\(appID)") { NSWorkspace.shared.open(url) }
            } }
        )
    }

    private func chooseList() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        panel.message = "Choose a Steam library export or a threshold-xr/game-library-1 list."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { await controller.importList(from: url, context: model.context) }
    }

    // MARK: Browse

    private var searchField: some View {
        TextField("Search games", text: $search)
            .textFieldStyle(.roundedBorder)
            .frame(maxWidth: 280)
    }

    /// Your games by catalogue game, to mark them in the whole catalogue.
    private var yours: [String: VRCatalogueMatch] {
        Dictionary(controller.matches.map { ($0.game.id, $0) }, uniquingKeysWith: { first, _ in first })
    }

    private var catalogueGameCount: Int {
        controller.catalogue?.games.filter { controller.implementationsByGame[$0.id]?.isEmpty == false }.count ?? 0
    }

    private var browse: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                Text("Every game in the catalogue, whether or not you have it. Games you have are marked.")
                    .font(.callout).foregroundStyle(.secondary)
                HStack(spacing: 12) {
                    searchField
                    Picker("Type", selection: $kind) {
                        Text("All types").tag(VRCatalogue.Kind?.none)
                        ForEach(VRCatalogue.Kind.allCases, id: \.self) { kind in
                            Text(kind.title).tag(Optional(kind))
                        }
                    }
                    .labelsHidden()
                    .fixedSize()
                    Toggle("Tested by Threshold XR", isOn: $testedOnly)
                    Spacer()
                    Text("\(browsed.count) games").font(.callout).foregroundStyle(.secondary)
                }
                let owned = yours
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(browsed, id: \.game.id) { entry in
                        Divider()
                        let match = owned[entry.game.id]
                        CatalogueGameCard(game: entry.game, implementations: entry.implementations,
                                          otherEditions: [], ownership: match.map(ownership),
                                          links: links(entry.game, match),
                                          record: { recording = RecordingTarget(game: entry.game, implementation: $0) })
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(4)
        }
    }

    private var browsed: [(game: VRCatalogue.Game, implementations: [VRCatalogue.Implementation])] {
        guard let catalogue = controller.catalogue else { return [] }
        let query = search.trimmingCharacters(in: .whitespaces)
        return catalogue.games.compactMap { game in
            guard query.isEmpty || game.name.localizedStandardContains(query) else { return nil }
            let implementations = (controller.implementationsByGame[game.id] ?? []).filter { implementation in
                (kind == nil || implementation.type == kind) && (!testedOnly || implementation.txr?.isEmpty == false)
            }
            return implementations.isEmpty ? nil : (game, implementations)
        }
        .sorted { $0.game.name.localizedCaseInsensitiveCompare($1.game.name) == .orderedAscending }
    }

    // MARK: Sources

    private var catalogueSource: String {
        switch controller.source {
        case .override(let url): "From \(url.lastPathComponent), set by THRESHOLD_VR_CATALOGUE."
        case .downloaded(_, let version): "Updated from GitHub: the catalogue from \(version.day) (\(version.shortCommit))."
        case .builtIn(_, let version?): "Built into this version of Threshold XR: the catalogue from \(version.day) (\(version.shortCommit))."
        case .builtIn(_, nil): "Built into this development build, from uncommitted changes."
        case nil: "No catalogue."
        }
    }

    private var canUpdate: Bool {
        switch controller.source {
        case .builtIn(_, .some), .downloaded: true
        default: false
        }
    }

    private var sources: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Catalogue").font(.callout.weight(.semibold)).foregroundStyle(.secondary)
            Text(catalogueSource).font(.caption).foregroundStyle(.secondary)
            if canUpdate {
                HStack(spacing: 10) {
                    Button("Check for Updates") {
                        Task { await controller.checkForUpdate(context: model.context, automatic: false) }
                    }
                    .disabled(controller.isCheckingForUpdate)
                    if case .downloaded = controller.source {
                        Button("Use Built-in Catalogue") {
                            Task { await controller.useBuiltInCatalogue(context: model.context) }
                        }
                    }
                    Toggle("Check daily", isOn: $autoUpdate)
                        .help("Once a day, ask GitHub whether the reviewed catalogue on main has changed. Nothing about you or your games is sent.")
                    if controller.isCheckingForUpdate { ProgressView().controlSize(.small) }
                }
                .controlSize(.small)
                if let message = controller.updateMessage {
                    Text(message).font(.caption).foregroundStyle(.secondary)
                }
            }
            Text("Sources").font(.callout.weight(.semibold)).foregroundStyle(.secondary)
                .padding(.top, 6)
            ForEach(controller.catalogue?.sources ?? [], id: \.id) { source in
                Text("\(source.name)\(source.licence.map { " (\($0))" } ?? "")")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Text("Imported entries are checked for review but not tested: a route is only marked tested where Threshold XR recorded a result. Results apply to the setup they were recorded on.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

func storeTitle(_ store: String) -> String {
    switch store {
    case "steam": "Steam"
    case "gog": "GOG"
    case "epic": "Epic Games Store"
    case "itch": "itch.io"
    case "microsoft": "Microsoft Store"
    default: store
    }
}

/// A game's Steam image and where it can be opened.
struct GameLinks {
    /// The Steam app whose header image to show: Steam's cached copy, else the store's.
    var imageAppID: UInt32?
    /// Shows the game in Applications, when Threshold XR lists it there.
    var application: (() -> Void)?
    /// Opens the game's page in Steam's library, when it is in the library on this Mac.
    var steamLibrary: (() -> Void)?
}

/// One game and its VR routes.
private struct CatalogueGameCard: View {
    let game: VRCatalogue.Game
    let implementations: [VRCatalogue.Implementation]
    let otherEditions: [VRCatalogue.Implementation]
    /// How the user has it, when they have it.
    let ownership: String?
    let links: GameLinks
    /// Opens Record Result for one of the routes.
    let record: (VRCatalogue.Implementation) -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            if let appID = links.imageAppID {
                SteamHeaderImage(appID: appID, fallbackSymbol: "gamecontroller")
            } else {
                ZStack {
                    RoundedRectangle(cornerRadius: 6).fill(.quaternary)
                    Image(systemName: "gamecontroller").font(.title2).foregroundStyle(.secondary)
                }
                .frame(width: 138, height: 64.5)
                .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Text(game.name).font(.headline)
                    if let ownership {
                        Text(ownership).font(.caption).foregroundStyle(.secondary)
                    }
                    if !game.isResolved {
                        Image(systemName: "questionmark.circle")
                            .foregroundStyle(.secondary)
                            .help("The catalogue could not tie this entry to a store product, so it may not match your copy.")
                            .accessibilityLabel("Store product not confirmed")
                    }
                    Spacer()
                    if let show = links.application {
                        Button("Show in Applications", systemImage: "arrow.right.circle", action: show)
                            .controlSize(.small)
                            .help("Go to this game in Applications, where Threshold XR can start it")
                    }
                    if let open = links.steamLibrary {
                        Button("Show in Steam", systemImage: "arrow.up.forward.app", action: open)
                            .controlSize(.small)
                            .help("Open this game's page in Steam's library, to install it, start it or change its properties")
                    }
                }
                ForEach(implementations) { implementation in
                    CatalogueRouteRow(implementation: implementation) { record(implementation) }
                }
                ForEach(otherEditions) { implementation in
                    CatalogueRouteRow(implementation: implementation, otherEdition: true) { record(implementation) }
                }
            }
        }
        .padding(.vertical, 10)
        .padding(.horizontal, 6)
    }
}

/// One way to play a game in VR.
private struct CatalogueRouteRow: View {
    let implementation: VRCatalogue.Implementation
    var otherEdition = false
    let record: () -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(implementation.name).font(.callout.weight(.medium))
                    Text(implementation.type.title)
                        .font(.caption.weight(.medium))
                        .padding(.horizontal, 6).padding(.vertical, 1)
                        .background(.quaternary, in: Capsule())
                    if implementation.isWorkInProgress {
                        Text("Work in progress").font(.caption).foregroundStyle(.secondary)
                    }
                    if let listing = implementation.listing {
                        Label("Listed by \(listing.source), not checked", systemImage: "questionmark.circle")
                            .font(.caption).foregroundStyle(.secondary)
                            .help(listingHelp(listing))
                    }
                    if implementation.hasLocalResult {
                        Label("Your result", systemImage: "person.crop.circle.badge.checkmark")
                            .font(.caption).foregroundStyle(.secondary)
                            .help("Includes a result recorded on this Mac that isn't in the catalogue yet")
                    }
                }
                Text(details)
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            status
            Button(action: record) {
                Image(systemName: "square.and.pencil")
            }
            .buttonStyle(.borderless)
            .help(implementation.hasLocalResult ? "Record or update your result for \(implementation.name)" : "Record how \(implementation.name) ran")
            .accessibilityLabel("Record a result for \(implementation.name)")
            if let link = implementation.link {
                Link(destination: link) {
                    Image(systemName: "arrow.up.right.square")
                }
                .help("Open \(link.host ?? "the project's page")")
                .accessibilityLabel("Open \(implementation.name)'s project page")
            }
        }
        .opacity(otherEdition ? 0.6 : 1)
    }

    @ViewBuilder
    private var status: some View {
        let results = implementation.txr ?? []
        if implementation.hasRegression {
            StatusPill(text: "Regressed", tone: .bad)
                .help(resultHelp(results))
        } else if results.isEmpty {
            StatusPill(text: VRCatalogue.Status.untested.title, tone: .inactive)
        } else {
            StatusPill(text: implementation.bestStatus.title, tone: tone(implementation.bestStatus))
                .help(resultHelp(results))
        }
    }

    private var details: String {
        var parts: [String] = []
        if otherEdition { parts.append("For another edition of this game") }
        if let apis = implementation.xr?.apis, !apis.isEmpty {
            parts.append(apis.map(apiTitle).joined(separator: ", "))
        }
        switch implementation.xr?.motionControls {
        case "yes": parts.append("Motion controls")
        case "partial": parts.append("Partial motion controls")
        case "no": parts.append("Gamepad")
        default: break
        }
        if let description = implementation.description, !description.isEmpty {
            parts.append(description)
        }
        return parts.joined(separator: " · ")
    }

    private func apiTitle(_ api: String) -> String {
        switch api {
        case "openxr": "OpenXR"
        case "openvr": "OpenVR"
        case "oculus": "Oculus"
        default: api
        }
    }

    private func listingHelp(_ listing: VRCatalogue.Implementation.Listing) -> String {
        var text = "From \(listing.source)'s list of VR ports"
        if listing.addedBy == "bot" { text += ", found by its discovery bot" }
        if let checked = listing.checked { text += ", version last confirmed \(checked)" }
        return text + ". Its details and links haven't been checked for the Threshold XR catalogue."
    }

    private func resultHelp(_ results: [VRCatalogue.Implementation.Result]) -> String {
        results.map { "\(VRCatalogue.routeTitle($0.route)): \($0.status.title) (\($0.date))\($0.regression == true ? ", regressed" : "")\($0.isLocal ? ", your result" : "")" }
            .joined(separator: "\n")
    }

    private func tone(_ status: VRCatalogue.Status) -> Tone {
        switch status {
        case .untested: .inactive
        case .blocked: .bad
        case .launches: .caution
        case .vrFunctional: .neutral
        case .playable, .verified: .good
        }
    }
}
