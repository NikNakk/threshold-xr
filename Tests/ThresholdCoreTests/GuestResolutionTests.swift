import Foundation
import Testing
@testable import ThresholdCore

struct GuestResolutionTests {
    private let listing = #"""
    [{"id":"demo","title":"Demo","guest":"linux","path":"/demo.json",
      "components":{"host":{"path":"/new/updated_host","exists":true}},
      "dependency_resolution":{"stack":{"id":"new","path":"/stack.json"},
        "runner":{"path":"/developer/bin/threshold-run","framework_runner":"/selected/bin/threshold-run"},
        "components":{"host":{"path":"/new/updated_host","source":"app_override"},
                      "optional":{"path":null,"source":"profile"}}}}]
    """#

    private func staleTarget(path: String = "/demo.json") throws -> LaunchTarget {
        let data = Data(#"[{"id":"demo","title":"Demo","guest":"linux","path":"\#(path)","components":{"host":{"path":"/old/host","exists":false}}}]"#.utf8)
        let profile = try #require(FrameworkCatalog.decode(data).first)
        var target = LaunchTarget(profile: profile, runner: URL(fileURLWithPath: "/old/bin/threshold-run"))
        target.environment = ["THRESHOLD_LAUNCH_STACK": "/old.json", "THRESHOLD_PROFILES": "/old",
                              "THRESHOLD_PACKAGE_MANAGER": "/old.py", "CUSTOM": "preserved"]
        return target
    }

    @Test func refreshReplacesStalePathsAndPreflightFromOneListing() async throws {
        let home = try TemporaryDirectory()
        let runner = try home.write("developer/bin/threshold-run", """
        #!/bin/sh
        test "$1" = --list && test "$2" = --json || exit 1
        test "$THRESHOLD_LAUNCH_STACK" = "\(home.url.path)/stack.json" || exit 2
        test "$THRESHOLD_PROFILES" = "\(home.url.path)/profiles" || exit 3
        test "$THRESHOLD_PACKAGE_MANAGER" = "\(home.url.path)/backend.py" || exit 4
        cat <<'JSON'
        \(listing)
        JSON
        """, executable: true)
        try home.write("stack.json", #"{"id":"new","framework_runner":"/selected/bin/threshold-run"}"#)
        let context = home.context(environment: [
            "PATH": "/usr/bin:/bin", "THRESHOLD_RUNTIME": "~/developer",
            "THRESHOLD_LAUNCH_STACK": "~/stack.json", "THRESHOLD_PACKAGE_MANAGER": "~/backend.py",
            "THRESHOLD_PROFILES": "~/profiles",
        ])
        let old = try staleTarget()
        #expect(old.guestDependencies == nil)
        #expect(!old.unavailableReasons.isEmpty)
        let target = try await old.resolvedForLaunch(context: context)
        #expect(target.url.path == runner.path)
        #expect(target.environment["CUSTOM"] == "preserved")
        #expect(target.environment["THRESHOLD_LAUNCH_STACK"] == home.url.appending(path: "stack.json").path)
        #expect(target.environment["THRESHOLD_PROFILES"] == home.url.appending(path: "profiles").path)
        #expect(target.environment["THRESHOLD_PACKAGE_MANAGER"] == home.url.appending(path: "backend.py").path)
        #expect(target.unavailableReasons.isEmpty)
        #expect(target.hostProcessName == "updated_host")
        let report = try #require(target.guestDependencies)
        #expect(report.runner.differsFromSelection)
        #expect(report.components["optional"]?.path == nil)
        #expect(report.stack?.id == "new")
        let log = try LaunchLog.create(in: home.url, target: target, environment: target.environment)
        let text = try String(contentsOf: log, encoding: .utf8)
        #expect(text.contains("# preflight dependency_resolution "))
        #expect(text.contains("app_override"))
    }

    @Test func savedRunnerAndProfileFallbackTrackSelectionRemoval() async throws {
        let home = try TemporaryDirectory()
        let runner = try home.write("release/bin/threshold-run", "#!/bin/sh\necho '\(listing)'", executable: true)
        let selection = LaunchStack.selectedURL(home: home.url)
        try ApplicationEditing.write(try JSONSerialization.data(withJSONObject: ["framework_runner": runner.path]), to: selection)
        let target = try await staleTarget().resolvedForLaunch(context: home.context())
        #expect(target.url.path == runner.path)
        #expect(target.environment["THRESHOLD_PROFILES"] == home.url.appending(path: "release/profiles").path)
        try FileManager.default.removeItem(at: selection)
        let refreshed = target.refreshingLaunchDependencies(context: home.context())
        #expect(refreshed.environment["THRESHOLD_LAUNCH_STACK"] == nil)
        #expect(refreshed.guestDependencies == nil)
        #expect(refreshed.url.path == home.url.appending(path: "Code/threshold-runtime/bin/threshold-run").path)
    }

    @Test func disappearedProfileBlocksLaunch() async throws {
        let home = try TemporaryDirectory()
        try home.write("Code/threshold-runtime/bin/threshold-run", "#!/bin/sh\necho '[]'", executable: true)
        await #expect(throws: FrameworkCatalogError.self) {
            try await staleTarget().resolvedForLaunch(context: home.context())
        }
    }

    @Test func profileFileChangeUnderSameIDBlocksLaunch() async throws {
        let home = try TemporaryDirectory()
        try home.write("Code/threshold-runtime/bin/threshold-run", "#!/bin/sh\necho '\(listing)'", executable: true)
        await #expect(throws: FrameworkCatalogError.self) {
            try await staleTarget(path: "/old.json").resolvedForLaunch(context: home.context())
        }
    }

    @Test func liveOverrideChangeDuringListingRequiresRetry() async throws {
        let home = try TemporaryDirectory()
        try home.write("stack.json", #"{"id":"old"}"#)
        try home.write("Code/threshold-runtime/bin/threshold-run", """
        #!/bin/sh
        echo '{"id":"old","local_build_overrides":{"alyxHost":"/updated"}}' > "$THRESHOLD_LAUNCH_STACK"
        echo '\(listing)'
        """, executable: true)
        let context = home.context(environment: ["THRESHOLD_LAUNCH_STACK": "~/stack.json"])
        await #expect(throws: FrameworkCatalogError.self) {
            try await staleTarget().resolvedForLaunch(context: context)
        }
    }
}
