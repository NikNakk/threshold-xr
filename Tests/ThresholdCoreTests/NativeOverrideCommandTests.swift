import Foundation
import Testing
@testable import ThresholdCore

struct NativeOverrideCommandTests {
    typealias Command = NativeOverrideCommand
    private let cwd = URL(fileURLWithPath: "/work")
    private let home = URL(fileURLWithPath: "/Users/test")

    private func parse(_ args: String) throws -> Command {
        try Command.parse(args.split(separator: " ").map(String.init), directory: cwd, home: home)
    }

    @Test func replaceClearsOmittedRolesOnBothSides() throws {
        let command = try parse("replace --dry-run")
        #expect(command.options.replaceBoth)
        #expect(command.action == .apply(set: [:], clear: [], clearAll: true))
        let plan = try Command.plan(saved: [.monado: cwd], savedWindows: [.monado: cwd],
                                    set: [:], clear: [], clearAll: true, windows: [:], replaceBoth: true)
        #expect(plan.native.isEmpty && plan.windows == [:] && plan.changesService)
    }

    @Test func namesEveryRoleAndAcceptsStoredForms() {
        #expect(Command.Role.allCases.map(Command.name) ==
            ["monado", "kosmickrisp", "xrizer", "quest-host", "alyx-host", "zink", "openxr-loader", "vulkan-loader"])
        for role in Command.Role.allCases {
            #expect(Command.role(Command.name(role)) == role)
            #expect(Command.role(role.rawValue) == role)
        }
        #expect(Command.role("KK") == .kosmickrisp)
        #expect(Command.role("quest_host") == .questHost)
        #expect(Command.role("bridge") == nil)
    }

    @Test func parsesSetPairsWithWindowsClients() throws {
        let command = try parse("set monado ~/m/macos-arm64 kk builds/icd.json --windows monado ~/m/macos-x86_64 --windows monado-arm64 /m/arm --dry-run")
        #expect(command.action == .apply(set: [
            .monado: URL(fileURLWithPath: "/Users/test/m/macos-arm64"),
            .kosmickrisp: URL(fileURLWithPath: "/work/builds/icd.json"),
        ], clear: [], clearAll: false))
        #expect(command.options.windows == [
            .monado: URL(fileURLWithPath: "/Users/test/m/macos-x86_64"),
            .monadoArm64: URL(fileURLWithPath: "/m/arm"),
        ])
        #expect(command.options.dryRun)
        // Windows clients alone are enough to set.
        #expect(try parse("set --windows monado /m").action == .apply(set: [:], clear: [], clearAll: false))
    }

    @Test func parsesListAndClear() throws {
        #expect(try parse("list").action == .list(json: false))
        #expect(try parse("list --json").action == .list(json: true))
        #expect(try parse("roles").action == .roles)
        #expect(try parse("clear monado kosmickrisp").action == .apply(set: [:], clear: [.monado, .kosmickrisp], clearAll: false))
        #expect(try parse("clear --all --home /tmp/h").options.home == URL(fileURLWithPath: "/tmp/h"))
    }

    @Test func rejectsMalformedArguments() {
        for args in ["", "set", "set monado", "set bridge /x", "set monado /a monado /b", "clear",
                     "clear --all monado", "list --dry-run", "list --windows monado /m", "set monado /a --all",
                     "set --windows nonsense /x", "set --windows monado /a --windows monado /b", "set --windows monado",
                     "reapply", "list extra", "roles --json"] {
            #expect(throws: Command.UsageError.self, "\(args)") { try parse(args) }
        }
        #expect(throws: Command.UsageError(Command.usage)) { try parse("--help") }
    }

    @Test func plansServiceChangesWithTheWindowsOverrides() throws {
        let a = URL(fileURLWithPath: "/a"), b = URL(fileURLWithPath: "/b"), c = URL(fileURLWithPath: "/c")
        let bridge: [Command.WindowsRole: URL] = [.bridge: a]
        // A host change leaves the plugin alone.
        var plan = try Command.plan(saved: [:], savedWindows: bridge, set: [.questHost: a], clear: [], clearAll: false, windows: [:])
        #expect(plan == .init(native: [.questHost: a], windows: nil, changesService: false))
        // A service change reapplies the saved Windows overrides, as the app does.
        plan = try Command.plan(saved: [:], savedWindows: bridge, set: [.monado: b], clear: [], clearAll: false, windows: [:])
        #expect(plan == .init(native: [.monado: b], windows: bridge, changesService: true))
        // With no Windows overrides there is no plugin to rebuild.
        plan = try Command.plan(saved: [:], savedWindows: [:], set: [.kosmickrisp: b], clear: [], clearAll: false, windows: [:])
        #expect(plan.windows == nil && plan.changesService)
        // --windows merges into the saved Windows overrides.
        plan = try Command.plan(saved: [.monado: b], savedWindows: bridge, set: [.monado: c], clear: [], clearAll: false,
                                windows: [.monado: c])
        #expect(plan.windows == [.bridge: a, .monado: c])
        // Clearing the service override is a service change too.
        plan = try Command.plan(saved: [.monado: b, .xrizer: a], savedWindows: [:], set: [:], clear: [.monado], clearAll: false, windows: [:])
        #expect(plan == .init(native: [.xrizer: a], windows: nil, changesService: true))
        plan = try Command.plan(saved: [.monado: b, .xrizer: a], savedWindows: [:], set: [:], clear: [], clearAll: true, windows: [:])
        #expect(plan.native.isEmpty)
        #expect(throws: Command.UsageError.self) {
            try Command.plan(saved: [.monado: b], savedWindows: [:], set: [.monado: b], clear: [], clearAll: false, windows: [:])
        }
        #expect(throws: Command.UsageError.self) {
            try Command.plan(saved: [:], savedWindows: [:], set: [:], clear: [.zink], clearAll: false, windows: [:])
        }
        #expect(throws: Command.UsageError.self) {
            try Command.plan(saved: [.zink: a], savedWindows: [:], set: [.zink: b], clear: [.zink], clearAll: false, windows: [:])
        }
    }

    @Test func checksMonadoAndDriverPaths() throws {
        let dir = try TemporaryDirectory()
        #expect(Command.notes(for: .monado, path: dir.url.appending(path: "missing")).first?.contains("does not exist") == true)
        #expect(Command.notes(for: .monado, path: dir.url).first?.contains("not a Monado install prefix") == true)
        let icd = try dir.write("icd.json", #"{"ICD":{"library_path":"libvulkan_kosmickrisp.dylib"}}"#)
        #expect(Command.notes(for: .kosmickrisp, path: icd).first?.contains("not a Vulkan ICD") == true)
        _ = try dir.write("libvulkan_kosmickrisp.dylib", "")
        #expect(Command.notes(for: .kosmickrisp, path: icd).isEmpty)
        #expect(Command.notes(for: .zink, path: dir.url).isEmpty)
    }

    @Test func requiresAnActiveStack() async throws {
        let dir = try TemporaryDirectory()
        await #expect(throws: Command.UsageError.self) {
            _ = try await parse("list").run(context: dir.context(), output: { _ in }, log: { _ in })
        }
        let out = CommandOutput()
        #expect(try await parse("roles").run(context: dir.context(), output: out.append, log: { _ in }) == 0)
        #expect(out.value.contains("quest-host") && out.value.contains("bin/monado-service"))
    }

    @Test func describesOverridesForPeopleAndScripts() {
        let paths: [Command.Role: URL] = [.monado: URL(fileURLWithPath: "/Users/test/Code/m"), .openXRLoader: URL(fileURLWithPath: "/l")]
        #expect(Command.describe(paths, json: false, home: home) == "  monado             ~/Code/m\n  openxr-loader      /l\n")
        #expect(Command.describe(paths, json: true, home: home) ==
            "{\n  \"monado\" : \"/Users/test/Code/m\",\n  \"openxr-loader\" : \"/l\"\n}\n")
        #expect(Command.describe([:], json: false, home: home).hasPrefix("No native overrides"))
    }
}
