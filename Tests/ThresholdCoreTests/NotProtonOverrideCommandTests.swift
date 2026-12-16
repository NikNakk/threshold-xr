import Foundation
import Testing
@testable import ThresholdCore

/// Collects a command's output across its `@Sendable` callbacks.
final class CommandOutput: @unchecked Sendable {
    private let lock = NSLock()
    private var text = ""
    func append(_ value: String) { lock.withLock { text += value } }
    var value: String { lock.withLock { text } }
}

struct NotProtonOverrideCommandTests {
    typealias Command = NotProtonOverrideCommand
    private let cwd = URL(fileURLWithPath: "/work")
    private let home = URL(fileURLWithPath: "/Users/test")

    private func parse(_ args: String) throws -> Command {
        try Command.parse(args.split(separator: " ").map(String.init), directory: cwd, home: home)
    }

    @Test func parsesSetPairsWithAliasesAndPaths() throws {
        let command = try parse("set bridge ~/Code/Builds/bridge-win32 xrizer builds/xrizer/windows-x86_64 UEVR /opt/uevr --dry-run")
        #expect(command.action == .apply(set: [
            .bridge: URL(fileURLWithPath: "/Users/test/Code/Builds/bridge-win32"),
            .xrizer: URL(fileURLWithPath: "/work/builds/xrizer/windows-x86_64"),
            .uevr: URL(fileURLWithPath: "/opt/uevr"),
        ], clear: [], clearAll: false))
        #expect(command.options.dryRun)
        #expect(try parse("set monado-arm64 /m kk-arm64 /k").action == .apply(
            set: [.monadoArm64: URL(fileURLWithPath: "/m"), .kosmickrispArm64: URL(fileURLWithPath: "/k")],
            clear: [], clearAll: false))
    }

    @Test func parsesListClearAndReapply() throws {
        #expect(try parse("list").action == .list(json: false))
        #expect(try parse("list --json").action == .list(json: true))
        #expect(try parse("roles").action == .roles)
        #expect(try parse("clear dxmt xrizer").action == .apply(set: [:], clear: [.dxmt, .xrizer], clearAll: false))
        #expect(try parse("clear --all").action == .apply(set: [:], clear: [], clearAll: true))
        #expect(try parse("reapply").action == .apply(set: [:], clear: [], clearAll: false))
        let tested = try parse("reapply --home /tmp/h --uevr ~/UEVR")
        #expect(tested.options.home == URL(fileURLWithPath: "/tmp/h"))
        #expect(tested.options.uevr == URL(fileURLWithPath: "/Users/test/UEVR"))
    }

    @Test func rejectsMalformedArguments() {
        for args in ["", "set", "set bridge", "set nonsense /x", "set bridge /a bridge /b", "clear",
                     "clear --all bridge", "list --dry-run", "reapply --json", "set bridge /a --all",
                     "list extra", "frobnicate", "reapply --uevr"] {
            #expect(throws: Command.UsageError.self, "\(args)") { try parse(args) }
        }
        #expect(throws: Command.UsageError(Command.usage)) { try parse("--help") }
    }

    @Test func plansCompleteSelectionFromSavedOverrides() throws {
        let a = URL(fileURLWithPath: "/a"), b = URL(fileURLWithPath: "/b"), c = URL(fileURLWithPath: "/c")
        let saved: [Command.Role: URL] = [.bridge: a, .dxmt: b]
        #expect(try Command.plan(saved: saved, set: [.xrizer: c], clear: [], clearAll: false) == [.bridge: a, .dxmt: b, .xrizer: c])
        #expect(try Command.plan(saved: saved, set: [.bridge: c], clear: [], clearAll: false) == [.bridge: c, .dxmt: b])
        #expect(try Command.plan(saved: saved, set: [:], clear: [.dxmt], clearAll: false) == [.bridge: a])
        #expect(try Command.plan(saved: saved, set: [:], clear: [], clearAll: false) == saved)
        #expect(try Command.plan(saved: saved, set: [:], clear: [], clearAll: true) == [:])
        #expect(try Command.plan(saved: saved, set: [.xrizer: c], clear: [], clearAll: true) == [.xrizer: c])
        #expect(throws: Command.UsageError.self) { try Command.plan(saved: saved, set: [:], clear: [.xrizer], clearAll: false) }
        #expect(throws: Command.UsageError.self) { try Command.plan(saved: [:], set: [:], clear: [], clearAll: false) }
        #expect(throws: Command.UsageError.self) { try Command.plan(saved: [:], set: [:], clear: [], clearAll: true) }
    }

    @Test func explainsHowXrizerFindsItsWin32Client() throws {
        let dir = try TemporaryDirectory()
        let dll = try dir.write("full/bin/vrclient_x64.dll", "x64")
        _ = try dir.write("full/bin/vrclient.dll", "x86")
        _ = try dir.write("x64only/bin/vrclient_x64.dll", "x64")
        let full = dir.url.appending(path: "full")
        #expect(Command.notes(for: .xrizer, path: full).first?.contains("32-bit bin/vrclient.dll") == true)
        #expect(Command.notes(for: .xrizer, path: dir.url.appending(path: "x64only")).first?.contains("no bin/vrclient.dll") == true)
        let file = try #require(Command.notes(for: .xrizer, path: dll).first)
        #expect(file.contains("only the 64-bit client") && file.contains(full.path))
        #expect(Command.notes(for: .xrizer, path: dir.url).first?.contains("no bin/vrclient_x64.dll") == true)
        #expect(Command.notes(for: .bridge, path: full).isEmpty)
        #expect(Command.notes(for: .bridge, path: dir.url.appending(path: "missing")).first?.contains("does not exist") == true)
    }

    @Test func readsTheAppsSavedUEVRFolder() throws {
        let dir = try TemporaryDirectory()
        let uevr = try dir.mkdir("UEVR")
        let suite = "threshold-tests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(try JSONEncoder().encode(["uevr": uevr.path]), forKey: Command.uevrDefaultsKey)
        #expect(Command.savedUEVRFolder(defaults) == nil)
        _ = try dir.write("UEVR/UEVRBackend.dll", "")
        #expect(Command.savedUEVRFolder(defaults)?.path == uevr.path)
        #expect(Command.savedUEVRFolder(nil) == nil)
    }

    @Test func requiresAnActiveStack() async throws {
        let dir = try TemporaryDirectory()
        let command = try parse("list")
        await #expect(throws: Command.UsageError.self) {
            _ = try await command.run(context: dir.context(), output: { _ in }, log: { _ in })
        }
        let out = CommandOutput()
        #expect(try await parse("roles").run(context: dir.context(), output: out.append, log: { _ in }) == 0)
        #expect(out.value.contains("uevr-injector") && out.value.contains("Windows xrizer"))
    }

    @Test func describesOverridesForPeopleAndScripts() {
        let windows: [Command.Role: URL] = [.xrizer: URL(fileURLWithPath: "/Users/test/Code/x"), .bridge: URL(fileURLWithPath: "/b")]
        let text = Command.describe(windows, json: false, home: home)
        #expect(text == "  bridge             /b\n  xrizer             ~/Code/x\n")
        #expect(Command.describe(windows, json: true, home: home) == "{\n  \"bridge\" : \"/b\",\n  \"xrizer\" : \"/Users/test/Code/x\"\n}\n")
        #expect(Command.describe([:], json: false, home: home).hasPrefix("No Windows overrides"))
    }
}
