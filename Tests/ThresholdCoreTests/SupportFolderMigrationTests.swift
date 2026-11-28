import Foundation
import Testing
@testable import ThresholdCore

struct SupportFolderMigrationTests {
    private func write(_ text: String, _ url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
    }

    @Test func movesLegacyFolderAndLeavesASymlink() throws {
        let home = try TemporaryDirectory()
        let context = home.context()
        let legacy = context.home(SupportFolderMigration.legacyFolder)
        try write("receipt", legacy.appending(path: "QuestApps/quest-1/receipt.json"))
        try write("old backup", legacy.appending(path: "Backups/sourcevr-before/a"))
        try write("clash old", legacy.appending(path: "Backups/same"))
        try write("plugin", legacy.appending(path: "NotProton/maps-1/notproton/plugins/threshold-xr.conf"))
        try write("new backup", context.support("Backups/launch-agent/b"))
        try write("clash new", context.support("Backups/same"))

        #expect(try SupportFolderMigration.migrate(context: context) == .migrated(["Backups", "NotProton", "QuestApps"]))

        #expect(try String(contentsOf: context.support("QuestApps/quest-1/receipt.json"), encoding: .utf8) == "receipt")
        #expect(FileProbe.exists(context.support("Backups/sourcevr-before/a")))
        #expect(FileProbe.exists(context.support("Backups/launch-agent/b")))
        #expect(try String(contentsOf: context.support("Backups/same"), encoding: .utf8) == "clash new")
        #expect(try String(contentsOf: context.support("Backups/same (from ThresholdXR)"), encoding: .utf8) == "clash old")
        // Paths recorded under the old name still resolve.
        let attributes = try FileManager.default.attributesOfItem(atPath: legacy.path)
        #expect(attributes[.type] as? FileAttributeType == .typeSymbolicLink)
        #expect(try String(contentsOf: legacy.appending(path: "NotProton/maps-1/notproton/plugins/threshold-xr.conf"),
                           encoding: .utf8) == "plugin")
        // A second run has nothing to do.
        #expect(try SupportFolderMigration.migrate(context: context) == .none)
    }

    @Test func doesNothingWithoutALegacyFolder() throws {
        let home = try TemporaryDirectory()
        #expect(try SupportFolderMigration.migrate(context: home.context()) == .none)
        #expect(!FileProbe.exists(home.context().home(SupportFolderMigration.legacyFolder)))
    }
}
