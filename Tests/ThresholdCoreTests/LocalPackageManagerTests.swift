import Foundation
import XCTest
@testable import ThresholdCore

final class LocalPackageManagerTests: XCTestCase {
    func testBundledBackendSnapshotsReusesAndPinsPackages() async throws {
        let temporary = try TemporaryDirectory()
        let host = try temporary.write("host", "#!/bin/sh\nexit 0\n", executable: true)
        let client = try temporary.write("client", "v25.1.0-1-gabcdef1")
        let recipe: [String: Any] = ["monado_build_tag": "v25.1.0-1-gabcdef1", "packages": [
            ["name": "monado", "files": ["lib/client": client.path],
             "generated_json": ["runtime.json": ["runtime": ["library_path": "lib/client"]]],
             "bindings": ["common": ["monado_client_manifest": "runtime.json"]]],
            ["name": "quest-host", "files": ["bin/host": host.path], "bindings": ["android": ["host": "bin/host"]]]]]
        let file = temporary.url.appending(path: "recipe.json")
        try JSONSerialization.data(withJSONObject: recipe).write(to: file)
        let manager = LocalPackageManager(root: temporary.url.appending(path: "store"))
        try await manager.installCommandLineTools()
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: temporary.url.appending(path: "Tools/threshold-packages").path))
        let isolatedSelection = temporary.url.appending(path: "selected-launch-stack.json")
        try Data("{}".utf8).write(to: isolatedSelection)
        try await manager.clear()
        XCTAssertFalse(FileManager.default.fileExists(atPath: isolatedSelection.path))
        let a = try await manager.snapshot(recipe: file, label: "fixture")
        let b = try await manager.snapshot(recipe: file)
        XCTAssertEqual(a.id, b.id)
        XCTAssertNotNil(a.native.guestComponents["android"]?["host"])
        try await manager.pin(a.id, name: "good")
        var listing = try await manager.list()
        XCTAssertEqual(listing.stacks.count, 1)
        XCTAssertEqual(listing.state.pins["good"], a.id)
        XCTAssertEqual(Set(listing.recipePackages), ["monado", "quest-host"])
        try await manager.unpin("good")
        listing = try await manager.list()
        XCTAssertNil(listing.state.pins["good"])
        let plan = try await manager.prune()
        XCTAssertTrue(plan.packages.isEmpty)
    }

    func testBundledClearRouteLeavesLiveBuildAndNativeBaseSelected() async throws {
        let home = try TemporaryDirectory()
        let manager = LocalPackageManager(root: home.url.appending(path: "store"))
        let selection = try home.write("selected-launch-stack.json", #"""
        {"id":"legacy-profile","native_stack_id":"native","native":{"runtime_json":"/local"},
         "local_build_overrides":{"questHost":"/custom"},"steam_play":{"legacy":true},
         "local_build_base":{"id":"native","native":{"runtime_json":"/original"},"windows_xr":{"old":true}}}
        """#)
        let before = try await manager.list()
        XCTAssertEqual(before.hasPreparedRoute, true)
        try await manager.clearPreparedRoute()
        let after = try await manager.list()
        XCTAssertEqual(after.hasPreparedRoute, false)
        let document = try XCTUnwrap(FileProbe.readJSONObject(selection))
        XCTAssertEqual(document["id"] as? String, "native")
        XCTAssertEqual((document["local_build_overrides"] as? [String: String])?["questHost"], "/custom")
        XCTAssertNil(document["steam_play"])
        let base = try XCTUnwrap(document["local_build_base"] as? [String: Any])
        XCTAssertNil(base["windows_xr"])
        XCTAssertEqual((base["native"] as? [String: String])?["runtime_json"], "/original")
    }

    func testLocalContractRoundTripPreservesPackageAndRouteExtensions() throws {
        let json = #"{"schema":"threshold-xr/launch-stack-1","id":"local","monado_build_tag":"tag","package_store":"/store","packages":{"host":{"id":"payload","manifest_sha256":"hash"}},"native":{"components":{},"runtime_json":"/runtime.json","guest_components":{"android":{"host":"/host"}},"future_native":{"enabled":true}},"monado_service_snapshot":{"sha256":"service"},"provenance":[{"component":"host","package_id":"payload","manifest_sha256":"hash","sources":[{"commit":"abc","dirty":true}]}],"windows_xr":{"future":"route"},"future_top":[1,true,"x"]}"#
        let document = try JSONDecoder().decode(LaunchStack.self, from: Data(json.utf8))
        let encoded = try JSONEncoder().encode(document)
        let before = try JSONDecoder().decode(StackJSON.self, from: Data(json.utf8))
        let after = try JSONDecoder().decode(StackJSON.self, from: encoded)
        // artifacts defaults to an empty map for legacy local documents.
        guard case var .object(expected) = before else { return XCTFail("Expected object") }
        expected["artifacts"] = .object([:])
        XCTAssertEqual(after, .object(expected))
    }

    func testReleasedRunnerUsesUserOwnedProfileCatalog() throws {
        let temporary = try TemporaryDirectory()
        let profile = #"{"schema":"threshold-runtime/app-profile-1","id":"demo","title":"Demo","guest":"android","components":{},"shared_components":["host"],"android":{"pin":"/pin","apk":"/apk","app_root":"/app","loader":"/loader"}}"#
        let original = try temporary.write("runtime/profiles/demo.json", profile)
        let context = temporary.context(environment: ["THRESHOLD_RUNTIME": temporary.url.appending(path: "runtime").path])
        try ApplicationEditing.ensureUserProfileDirectory(context: context)
        let copied = ApplicationEditing.profileDirectory(context: context).appending(path: "demo.json")
        XCTAssertNotEqual(copied, original)
        XCTAssertEqual(try Data(contentsOf: copied), try Data(contentsOf: original))
        try ApplicationEditing.ensureUserProfileDirectory(context: context)
        XCTAssertTrue(FileManager.default.fileExists(atPath: original.path))
    }

    func testRunnerDiscoveryUsesSelectedReleaseAndHonoursExplicitDeveloperOverride() throws {
        let temporary = try TemporaryDirectory()
        let selected = LaunchStack.selectedURL(home: temporary.url)
        try FileManager.default.createDirectory(at: selected.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"framework_runner":"/released/bin/threshold-run"}"#.utf8).write(to: selected)
        XCTAssertEqual(FrameworkCatalog.runner(context: temporary.context()).path, "/released/bin/threshold-run")
        XCTAssertEqual(FrameworkCatalog.runner(context: temporary.context(environment: ["THRESHOLD_RUNTIME": "/developer"])).path,
                       "/developer/bin/threshold-run")
    }

    func testDiscoveryReportsSharedHostInsteadOfWorkspaceGuess() throws {
        let temporary = try TemporaryDirectory()
        let host = try temporary.write("package/bin/quest_host", "host", executable: true)
        let selected = LaunchStack.selectedURL(home: temporary.url)
        try FileManager.default.createDirectory(at: selected.deletingLastPathComponent(), withIntermediateDirectories: true)
        let document: [String: Any] = ["native": ["components": [:], "guest_components": ["android": ["host": host.path]]]]
        try JSONSerialization.data(withJSONObject: document).write(to: selected)
        let statuses = ComponentDiscovery(context: temporary.context()).discoverAll()
        XCTAssertEqual(statuses.first { $0.id == .questHost }?.location, host.path)
        XCTAssertEqual(statuses.first { $0.id == .questHost }?.state, .detected)
    }

    func testPackageBackendRegressionSuite() throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = [LocalPackageManager.bundledHelper.deletingLastPathComponent().appending(path: "test_package_store.py").path]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run(); process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
    }
}
