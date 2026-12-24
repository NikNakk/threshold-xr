import Testing
@testable import ThresholdCore

struct WindowsSetupRequirementsTests {
    @Test func detectsInstalledSoftwareAndRosettaReceipt() async throws {
        let home = try TemporaryDirectory()
        try home.mkdir("Applications/CrossOver.app")
        try home.write("Library/Application Support/notproton/plugin-host.dylib", "host")
        try home.write("Library/Application Support/notproton/tools", "notproton-fixture\t26.3\trosetta")
        try home.write("Library/Application Support/Steam/compatibilitytools.d/notproton-fixture/run", "", executable: true)
        let runner = FakeRunner { _ in .init(exitCode: 0) }
        let checked = await WindowsSetupRequirements.check(context: home.context(), runner: runner)
        #expect(checked.crossOverFound)
        #expect(checked.notProtonConfigured)
        #expect(checked.rosettaReceiptFound == true)
        #expect(runner.recorded == [["--pkg-info", "com.apple.pkg.RosettaUpdateAuto"], ["-p"]])
    }

    @Test func distinguishesMissingReceiptFromATimedOutCheck() async throws {
        let home = try TemporaryDirectory()
        let missing = await WindowsSetupRequirements.check(context: home.context(), runner: FakeRunner { _ in .init(exitCode: 1) })
        #expect(!missing.crossOverFound)
        #expect(!missing.notProtonConfigured)
        #expect(missing.rosettaReceiptFound == false)
        let unavailable = await WindowsSetupRequirements.check(context: home.context(),
                                                               runner: FakeRunner { _ in .init(exitCode: 1, timedOut: true) })
        #expect(unavailable.rosettaReceiptFound == nil)
    }

    @Test func appleToolsAreFoundWithoutRunningTheirStubs() async throws {
        let home = try TemporaryDirectory()
        try home.write("Tools/usr/bin/python3", "")
        let tools = home.url.appending(path: "Tools").path
        let runner = FakeRunner { _ in .init(exitCode: 0, standardOutput: tools + "\n") }
        #expect(await DeveloperTools.isInstalled(runner: runner))
        #expect(runner.recorded == [["-p"]])
        #expect(await !DeveloperTools.isInstalled(runner: FakeRunner { _ in .init(exitCode: 2) }))
        // Xcode was deleted, but it is still the selected folder.
        #expect(await !DeveloperTools.isInstalled(runner: FakeRunner { _ in .init(exitCode: 0, standardOutput: "/nonexistent/Xcode.app/Contents/Developer\n") }))
    }
}
