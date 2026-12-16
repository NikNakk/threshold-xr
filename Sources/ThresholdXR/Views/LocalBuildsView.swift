import SwiftUI
import ThresholdCore
import UniformTypeIdentifiers

/// Local builds and downloaded releases feed the same shared native selection.
struct LocalBuildsView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var recipe: URL?
    @State private var label = ""
    @State private var changed = "all"
    @State private var app = ""
    @State private var package = ""
    @State private var sourceStack = ""
    @State private var reason = ""
    @State private var chosenRecipePackages: [String] = []

    private var recipePackages: [String] {
        recipe == nil ? model.localPackages?.recipePackages ?? [] : chosenRecipePackages
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Build Snapshots").font(.title2.bold())
                Spacer()
                if model.isManagingPackages { ProgressView().controlSize(.small) }
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Text("Save copies of compiled components to reuse a build later. Use Local Build Overrides to test files directly from your build directory.")
                .foregroundStyle(.secondary)
            Form {
                Section("Capture a Snapshot") {
                    HStack {
                        Text(recipe?.lastPathComponent ?? "Saved build recipe")
                        Spacer()
                        Button("Choose Recipe…") {
                            let panel = NSOpenPanel()
                            panel.allowedContentTypes = [.json]
                            panel.message = "Choose a local runtime build recipe."
                            if panel.runModal() == .OK, let url = panel.url, url != recipe {
                                chosenRecipePackages = []
                                recipe = url
                                changed = "all"
                            }
                        }
                        if recipe != nil {
                            Button("Use Saved Recipe") {
                                recipe = nil
                                changed = "all"
                            }
                        }
                    }
                    Picker("Components to capture", selection: $changed) {
                        Text("All recipe components").tag("all")
                        ForEach(recipePackages, id: \.self) { Text($0).tag($0) }
                    }
                    TextField("Build name (optional)", text: $label)
                    Button("Capture Snapshot") {
                        let recipe = recipe, label = label, only = changed == "all" ? [] : [changed]
                        Task { await model.managePackages("Captured a local build. Select it below when ready to use it.") {
                            _ = try await $0.snapshot(recipe: recipe, only: only, label: label)
                        } }
                    }
                }
                Section("Saved Snapshots") {
                    if model.localPackages?.stacks.isEmpty != false {
                        Text("Capture a snapshot to save a reusable build.").foregroundStyle(.secondary)
                    }
                    ForEach(model.localPackages?.stacks ?? []) { stack in
                        HStack {
                            VStack(alignment: .leading) {
                                Text(stack.label ?? String(stack.id.prefix(12))).font(.headline)
                                Text(String(stack.id.prefix(12))).font(.caption.monospaced()).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if model.localPackages?.selected == stack.id { Text("Selected for native apps").foregroundStyle(.secondary) }
                            if !stack.available { Text("Payload expired").foregroundStyle(.secondary) }
                            Button("Use in Native Apps") { Task { await model.managePackages("Selected shared build \(stack.label ?? stack.id).") {
                                try await $0.activate(stack.id)
                            } } }.disabled(!stack.available || model.localPackages?.selected == stack.id)
                            let pin = model.localPackages?.state.pins.first(where: { $0.value == stack.id })?.key
                            Button(pin == nil ? "Pin" : "Unpin") {
                                Task { await model.managePackages(pin == nil ? "Pinned build for rollback." : "Removed build pin.") {
                                    if let pin { try await $0.unpin(pin) }
                                    else { try await $0.pin(stack.id, name: "kept-" + String(stack.id.prefix(16))) }
                                } }
                            }.disabled(!stack.available && pin == nil)
                        }
                    }
                }
                Section {
                    DisclosureGroup("Per-app package pins") {
                        Picker("Application", selection: $app) {
                            Text("Choose an app").tag("")
                            ForEach(model.applications.targets.filter { $0.frameworkProfileID != nil }) { target in
                                Text(target.title).tag(target.frameworkProfileID!)
                            }
                        }
                        Picker("Component", selection: $package) {
                            Text("Choose a component").tag("")
                            ForEach((model.localPackages?.recipePackages ?? []).filter { $0 != "runtime-tools" }, id: \.self) { Text($0).tag($0) }
                        }
                        Picker("Build", selection: $sourceStack) {
                            Text("Choose a build").tag("")
                            ForEach((model.localPackages?.stacks ?? []).filter(\.available)) { stack in
                                Text(stack.label ?? String(stack.id.prefix(12))).tag(stack.id)
                            }
                        }
                        TextField("Reason for pinning this build", text: $reason)
                        Button("Pin for This App") {
                            let app = app, package = package, stack = sourceStack, reason = reason
                            Task { await model.managePackages("Updated app component exception.") {
                                try await $0.override(profile: app, package: package, stack: stack, reason: reason)
                            } }
                        }.disabled(app.isEmpty || package.isEmpty || sourceStack.isEmpty || reason.trimmingCharacters(in: .whitespaces).isEmpty)
                        ForEach((model.localPackages?.state.appOverrides.keys.sorted() ?? []), id: \.self) { profile in
                            ForEach((model.localPackages?.state.appOverrides[profile]?.keys.sorted() ?? []), id: \.self) { name in
                                HStack {
                                    Text("\(profile) · \(name): \(model.localPackages?.state.appOverrides[profile]?[name]?.reason ?? "")")
                                    Spacer()
                                    Button("Use Shared Build") { Task { await model.managePackages("Removed app component exception.") {
                                        try await $0.clearOverride(profile: profile, package: name)
                                    } } }
                                }
                            }
                        }
                    }
                }
                Section {
                    DisclosureGroup("Snapshot Storage") {
                        Text("Keeps the current build, three recent builds, pinned builds and app exceptions. Build directories, games and saves are outside this store.")
                            .foregroundStyle(.secondary)
                        Button("Review Old Packages") { Task { await model.previewPackageCleanup() } }
                        if let plan = model.packagePrunePlan {
                            Text("\(plan.packages.count) unused packages · \(ByteCountFormatter.string(fromByteCount: plan.logicalBytes, countStyle: .file)) logical size")
                            Button("Remove \(plan.packages.count) Unused Packages") {
                                Task { await model.managePackages("Removed unreferenced runtime packages.") {
                                    _ = try await $0.prune(apply: true)
                                }; await model.previewPackageCleanup() }
                            }.disabled(plan.packages.isEmpty)
                        }
                    }
                }
            }
            .formStyle(.grouped)
            .disabled(model.isManagingPackages)
        }
        .padding()
        .frame(minWidth: 720, idealWidth: 800, minHeight: 600, idealHeight: 760)
        .task { await model.refreshLocalPackages() }
        .task(id: recipe) {
            guard let recipe else { return }
            let names = await Task.detached(priority: .utility) {
                struct Recipe: Decodable {
                    struct Package: Decodable { let name: String }
                    let packages: [Package]
                }
                guard let data = try? Data(contentsOf: recipe),
                      let decoded = try? JSONDecoder().decode(Recipe.self, from: data) else { return [String]() }
                return Array(Set(decoded.packages.map(\.name))).sorted()
            }.value
            if !Task.isCancelled { chosenRecipePackages = names }
        }
    }
}
