import SwiftUI
import ThresholdCore

enum SidebarItem: RawRepresentable, CaseIterable, Identifiable, Hashable {
    case home, applications
    /// The Applications page showing one source only.
    case applicationsFrom(ApplicationCatalog.Source)
    case vrCatalogue, components, headset, settings, diagnostics

    static let allCases: [SidebarItem] =
        [.home, .applications] + ApplicationCatalog.Source.allCases.map(SidebarItem.applicationsFrom)
        + [.vrCatalogue, .components, .headset, .settings, .diagnostics]

    /// Saved as the window's selection, so these must stay stable.
    var rawValue: String {
        switch self {
        case .home: "home"
        case .applications: "applications"
        case .applicationsFrom(let source): "applications-\(source.rawValue)"
        case .vrCatalogue: "vr-catalogue"
        case .components: "components"
        case .headset: "headset"
        case .settings: "settings"
        case .diagnostics: "diagnostics"
        }
    }

    init?(rawValue: String) {
        guard let item = Self.allCases.first(where: { $0.rawValue == rawValue }) else { return nil }
        self = item
    }

    var id: String { rawValue }

    /// Set for the rows that filter the Applications page.
    var applicationSource: ApplicationCatalog.Source? {
        if case .applicationsFrom(let source) = self { source } else { nil }
    }

    var title: String {
        switch self {
        case .home: "Home"
        case .applications: "Applications"
        case .applicationsFrom(let source): source.title
        case .vrCatalogue: "VR Catalogue"
        case .components: "Components"
        case .headset: "Headset"
        case .settings: "Settings"
        case .diagnostics: "Diagnostics"
        }
    }

    var systemImage: String {
        switch self {
        case .home: "house"
        case .applications: "square.grid.2x2"
        case .applicationsFrom(.shellCatalog): "slider.horizontal.3"
        case .applicationsFrom(.framework): "cube"
        case .applicationsFrom(.native): "macwindow"
        case .applicationsFrom(.steam): "gamecontroller"
        case .vrCatalogue: "books.vertical"
        case .components: "shippingbox"
        case .headset: "visionpro"
        case .settings: "gearshape"
        case .diagnostics: "stethoscope"
        }
    }
}

struct ContentView: View {
    @Environment(AppModel.self) private var model
    @SceneStorage("sidebarSelection") private var selection: SidebarItem = .home
    @State private var pendingSelection: SidebarItem?

    private var guardedSelection: Binding<SidebarItem> {
        Binding(
            get: { selection },
            set: { next in
                if selection == .settings, next != .settings, !model.monadoSettingDrafts.isEmpty {
                    pendingSelection = next
                } else {
                    selection = next
                }
            }
        )
    }

    var body: some View {
        @Bindable var model = model
        NavigationSplitView {
            SidebarList(selection: guardedSelection)
                .navigationSplitViewColumnWidth(min: 225, ideal: 225)
        } detail: {
            SidebarDetail(selection: guardedSelection)
                .navigationTitle(selection.title)
        }
        .sheet(isPresented: $model.showSetupAssistant) { SetupAssistantView().environment(model) }
        .confirmationDialog(
            "You have unsaved Monado settings",
            isPresented: Binding(get: { pendingSelection != nil }, set: { if !$0 { pendingSelection = nil } }),
            titleVisibility: .visible
        ) {
            if model.monadoDraftValidationProblem == nil {
                let autoReload = model.monado?.isServiceRunning == false
                Button(autoReload ? "Save & Apply" : "Save Changes") {
                    guard let next = pendingSelection else { return }
                    pendingSelection = nil
                    Task {
                        if await model.saveMonadoSettingDrafts(autoReload: autoReload) {
                            selection = next
                        }
                    }
                }
            }
            Button("Discard Changes", role: .destructive) {
                guard let next = pendingSelection else { return }
                model.monadoSettingDrafts.removeAll()
                pendingSelection = nil
                selection = next
            }
            Button("Stay in Settings", role: .cancel) {
                pendingSelection = nil
            }
        } message: {
            let count = model.monadoSettingDrafts.count
            Text("Save or discard your \(count) unsaved Monado \(count == 1 ? "change" : "changes") before leaving Settings.")
        }
        .toolbar {
            ToolbarItem {
                Button("Set Up…", systemImage: "checklist") { model.showSetupAssistant = true }
                    .help("Check what Threshold XR needs and fix anything missing.")
            }
        }
        .alert(item: $model.error) { error in
            Alert(
                title: Text(error.title),
                message: Text([error.message, error.suggestion].compactMap { $0 }.joined(separator: "\n\n")),
                dismissButton: .default(Text("OK"))
            )
        }
    }

}

/// The sidebar's rows. The application sources sit indented under Applications.
struct SidebarList: View {
    @Environment(AppModel.self) private var model
    @Binding var selection: SidebarItem

    var body: some View {
        List(selection: Binding($selection)) {
            Section("Play") {
                ForEach(playItems) { row($0) }
            }
            Section("System") {
                ForEach(systemItems) { row($0) }
            }
        }
    }

    private func row(_ item: SidebarItem) -> some View {
        Label(item.title, systemImage: item.systemImage)
            .padding(.leading, item.applicationSource == nil ? 0 : 16)
            .badge(badge(for: item))
            .tag(item)
    }

    private var playItems: [SidebarItem] {
        let sources = ApplicationCatalog.Source.allCases
            .map(SidebarItem.applicationsFrom)
            .filter { item in
                guard let source = item.applicationSource else { return true }
                return model.showsApplications(from: source) || item == selection
            }
        return [.home, .applications] + sources + [.vrCatalogue, .headset]
    }

    private var systemItems: [SidebarItem] {
        [.components, .settings, .diagnostics]
    }

    private func badge(for item: SidebarItem) -> Int {
        switch item {
        case .settings:
            let pending = model.monado?.pendingEnvironmentChanges.isEmpty == false ? 1 : 0
            return model.monadoSettingDrafts.count + pending
        default: return 0
        }
    }
}

/// The page for the sidebar's selection.
struct SidebarDetail: View {
    @Binding var selection: SidebarItem

    var body: some View {
        switch selection {
        case .home: HomeView(selection: $selection)
        case .applications: ApplicationsView()
        case .applicationsFrom(let source): ApplicationsView(source: source).id(source)
        case .vrCatalogue: VRCatalogueView(selection: $selection)
        case .components: ComponentsView()
        case .headset: HeadsetView()
        case .settings: SettingsView()
        case .diagnostics: DiagnosticsView()
        }
    }
}
