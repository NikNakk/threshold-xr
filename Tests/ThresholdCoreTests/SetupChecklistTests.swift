import Foundation
import Testing
@testable import ThresholdCore

struct SetupChecklistTests {
    private static let stable = PublishedStack(
        stack: ReleaseStack(schema: "threshold-xr/stack-1", id: "stack-stable-20261206", channel: "stable", releases: []),
        channel: .stable, publishedAt: nil)

    private func inputs(installed: Bool = true, service: MonadoStatus.ServiceState? = .idle, selects: Bool = true,
                        active: String? = nil, activeHasPlugin: Bool = false, windows: Bool = false,
                        requirements: WindowsSetupRequirements? = nil, plugin: Bool = false) -> SetupChecklist.Inputs {
        .init(installState: installed ? .installed : .notInstalled, serviceState: service, selectsInstalledRuntime: selects,
              headsetConnected: false, activeStackID: active, activeStackHasWindowsPlugin: activeHasPlugin,
              recommended: Self.stable, catalogueError: nil, wantsWindowsGames: windows,
              windows: requirements, windowsPluginInstalled: plugin)
    }

    @Test func freshMacNeedsTheRecommendedStackAndBlocksLaterSteps() {
        let list = SetupChecklist(inputs(installed: false, service: .notRegistered, selects: false))
        #expect(list[.stack]?.state == .needsAction("Install and activate stack-stable-20261206, the recommended stable stack."))
        #expect(list[.service]?.state == .waiting("Install a stack first."))
        #expect(list[.registration]?.state == .waiting("Install a stack first."))
        #expect(list.needsAttention)
        #expect(list[.rosetta] == nil, "Windows steps appear only when asked for")
    }

    @Test func adoptedInstallWithLoadedServiceIsComplete() {
        let list = SetupChecklist(inputs())
        #expect(list[.stack]?.state.isDone == true)
        #expect(!list.needsAttention)
        #expect(list[.headset]?.required == false, "setup never depends on the headset")
    }

    @Test func unloadedServiceAndOtherRuntimeNeedAction() {
        let list = SetupChecklist(inputs(service: .notLoaded, selects: false))
        guard case .needsAction? = list[.service]?.state, case .needsAction? = list[.registration]?.state else {
            Issue.record("expected both steps to need action"); return
        }
        #expect(list.needsAttention)
    }

    @Test func windowsPluginFollowsTheActiveStack() {
        let ready = WindowsSetupRequirements(crossOverFound: true, rosettaReceiptFound: true, notProtonConfigured: true)
        var list = SetupChecklist(inputs(active: "stack-stable-20261206", windows: true, requirements: ready))
        #expect(list[.windowsPlugin]?.state == .needsAction("Compose the Threshold XR plugin for NotProton."))
        list = SetupChecklist(inputs(active: "stack-stable-20261206", windows: true, requirements: ready, plugin: true))
        guard case .needsAction? = list[.windowsPlugin]?.state else { Issue.record("stale plugin should need a rebuild"); return }
        list = SetupChecklist(inputs(active: "stack-stable-20261206", activeHasPlugin: true, windows: true, requirements: ready, plugin: true))
        #expect(list[.windowsPlugin]?.state.isDone == true)
        #expect(!list.needsAttention)
    }

    @Test func windowsVersionsCheckedAgainstMinimumAndTested() {
        let ready = WindowsSetupRequirements(crossOverFound: true, rosettaReceiptFound: true, notProtonConfigured: true)
        let compatibility = WindowsCompatibility(minimum: .init(crossover: "26.3.0.39832", notproton: "1.2.8"),
                                                 tested: [.init(runner: "crossover", version: "26.3.0.39832", notproton: "1.2.9"),
                                                          .init(runner: "wine", version: "11.0", notproton: nil)])
        func tools(_ builds: [String], _ notproton: String?) -> SetupChecklist.State? {
            var input = inputs(windows: true, requirements: ready)
            input.windowsCompatibility = compatibility
            input.crossOverRunnerBuilds = builds
            input.notProtonVersion = notproton
            return SetupChecklist(input)[.windowsTools]?.state
        }
        #expect(tools(["26.3.0.39832"], "1.2.9") == .done("CrossOver 26.3.0.39832 with NotProton 1.2.9: a tested combination."))
        // Newer is allowed, and labelled untested.
        let newer = tools(["27.0.0.41303-fex"], "1.3.0")
        #expect(newer?.isDone == true)
        #expect(newer?.detail.contains("not the tested combination") == true)
        // Below the minimum blocks setup.
        guard case .needsAction? = tools(["26.3.0.39832"], "1.2.7"),
              case .needsAction? = tools(["26.2.0.1"], "1.2.9") else {
            Issue.record("versions below the minimum should need action"); return
        }
        #expect(WindowsCompatibility.isAtLeast("1.2.10", "1.2.9"))
        #expect(!WindowsCompatibility.isAtLeast("1.2", "1.2.1"))
    }

    @Test func missingWindowsToolsBlockThePlugin() {
        let missing = WindowsSetupRequirements(crossOverFound: false, rosettaReceiptFound: false, notProtonConfigured: false)
        let list = SetupChecklist(inputs(windows: true, requirements: missing))
        #expect(list[.rosetta]?.state == .needsAction("Install Rosetta, then check again."))
        #expect(list[.windowsTools]?.state == .needsAction("Install CrossOver and NotProton with a Rosetta runner, then check again."))
        #expect(list[.windowsPlugin]?.state == .waiting("Finish the steps above first."))
    }

    @Test func friendlyStackNamesFormatDatesAndVariants() {
        #expect(SetupChecklist.friendlyStackName("stack-experimental-foveation-20261210-4") == "Experimental · Foveation — 10 Dec 2026 (rev 4)")
        #expect(SetupChecklist.friendlyStackName("stack-experimental-20261207-2") == "Experimental — 7 Dec 2026 (rev 2)")
        #expect(SetupChecklist.friendlyStackName("stack-stable-20261215") == "Stable — 15 Dec 2026")
        let digest = String(repeating: "a", count: 64)
        #expect(SetupChecklist.friendlyStackName(digest) == "Shared build aaaaaaaaaaaa")
    }
}
