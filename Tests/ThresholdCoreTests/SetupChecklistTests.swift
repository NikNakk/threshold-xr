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
        #expect(list[.stack]?.state == .needsAction("Install the software your headset needs: Stable — 6 Dec 2026."))
        #expect(list[.service]?.state == .waiting("Install the VR components first."))
        #expect(list[.registration]?.state == .waiting("Install the VR components first."))
        #expect(list.needsAttention)
        #expect(list[.rosetta] == nil, "Windows steps appear only when asked for")
    }

    @Test func adoptedInstallWithLoadedServiceIsComplete() {
        let list = SetupChecklist(inputs())
        #expect(list[.stack]?.state.isDone == true)
        #expect(!list.needsAttention)
        #expect(list[.headset]?.required == false, "setup never depends on the headset")
    }

    @Test func componentsChosenForAnOlderMacOSAreInstalledAgain() {
        var values = inputs(active: "stack-stable-20261206")
        #expect(SetupChecklist(values)[.stack]?.state.isDone == true)
        values.chosenForOlderMacOS = true
        #expect(SetupChecklist(values).needsAttention)
    }

    @Test func eyeHeightAndControllersAreOfferedButNeverRequired() {
        var values = inputs()
        #expect(SetupChecklist(values)[.eyeHeight] == nil, "the settings could not be read")
        #expect(SetupChecklist(values)[.controllers] == nil)
        values.eyeHeight = 0
        values.controllersTracked = false
        var list = SetupChecklist(values)
        guard case .optional? = list[.eyeHeight]?.state, case .optional? = list[.controllers]?.state else {
            Issue.record("expected both to be offered"); return
        }
        #expect(!list.needsAttention)
        values.eyeHeight = 1.72
        values.controllersTracked = true
        list = SetupChecklist(values)
        #expect(list[.eyeHeight]?.state.isDone == true)
        #expect(list[.controllers] == nil, "nothing to say when they are tracked")
        values.installState = .notInstalled
        #expect(SetupChecklist(values)[.eyeHeight] == nil, "there is nowhere to save it yet")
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
        #expect(list[.windowsPlugin]?.state == .needsAction("Install the plugin that connects Windows games to your headset."))
        list = SetupChecklist(inputs(active: "stack-stable-20261206", windows: true, requirements: ready, plugin: true))
        guard case .needsAction? = list[.windowsPlugin]?.state else { Issue.record("stale plugin should need a rebuild"); return }
        list = SetupChecklist(inputs(active: "stack-stable-20261206", activeHasPlugin: true, windows: true, requirements: ready, plugin: true))
        #expect(list[.windowsPlugin]?.state.isDone == true)
        #expect(!list.needsAttention)
    }

    @Test func windowsVersionsCheckedAgainstMinimumAndTested() {
        let ready = WindowsSetupRequirements(crossOverFound: true, rosettaReceiptFound: true, notProtonConfigured: true)
        let compatibility = WindowsCompatibility(minimum: .init(crossover: "26.3.0.39832", notproton: "1.3.1"),
                                                 tested: [.init(runner: "crossover", version: "26.3.0.39832", notproton: "1.3.1"),
                                                          .init(runner: "wine", version: "11.0", notproton: nil)])
        func tools(_ builds: [String], _ notproton: String?) -> SetupChecklist.State? {
            var input = inputs(windows: true, requirements: ready)
            input.windowsCompatibility = compatibility
            input.crossOverRunnerBuilds = builds
            input.notProtonVersion = notproton
            return SetupChecklist(input)[.windowsTools]?.state
        }
        #expect(tools(["26.3.0.39832"], "1.3.1") == .done("CrossOver 26.3.0.39832 with NotProton 1.3.1. These versions are tested together."))
        // Newer is allowed, and labelled untested.
        let newer = tools(["27.0.0.41303-fex"], "1.3.3")
        #expect(newer?.isDone == true)
        #expect(newer?.detail.contains("hasn't been tested") == true)
        // Below the minimum blocks setup.
        guard case .needsAction? = tools(["26.3.0.39832"], "1.3.0"),
              case .needsAction? = tools(["26.2.0.1"], "1.3.1") else {
            Issue.record("versions below the minimum should need action"); return
        }
        #expect(WindowsCompatibility.isAtLeast("1.2.10", "1.2.9"))
        #expect(!WindowsCompatibility.isAtLeast("1.2", "1.2.1"))
    }

    @Test func missingWindowsToolsBlockThePlugin() {
        let missing = WindowsSetupRequirements(crossOverFound: false, rosettaReceiptFound: false, notProtonConfigured: false)
        let list = SetupChecklist(inputs(windows: true, requirements: missing))
        #expect(list[.rosetta]?.state == .needsAction("Install Rosetta, Apple's software for running Intel apps, then check again."))
        #expect(list[.windowsTools]?.state == .needsAction("Install CrossOver and NotProton, and follow NotProton's own setup. Then check again."))
        #expect(list[.windowsPlugin]?.state == .waiting("Finish the steps above first."))
    }

    @Test func onlyANewerStackIsAnUpdate() {
        let newest = "stack-experimental-20261217"
        #expect(SetupChecklist.offer(newest, active: nil) == .install)
        #expect(SetupChecklist.offer(newest, active: newest) == .none)
        #expect(SetupChecklist.offer(newest, active: "stack-experimental-20261213-2") == .update)
        #expect(SetupChecklist.offer("stack-experimental-20261217-2", active: newest) == .update)
        #expect(SetupChecklist.offer("stack-experimental-20261217-10", active: "stack-experimental-20261217-9") == .update)
        // Named stacks are ordered by date like any other.
        #expect(SetupChecklist.offer(newest, active: "stack-experimental-asw-20261221") == .none)
        #expect(SetupChecklist.offer(newest, active: "stack-experimental-foveation-20261210-4") == .update)
        #expect(SetupChecklist.offer("stack-experimental-asw-20261221", active: newest) == .update)
        #expect(SetupChecklist.offer("stack-stable-20261206", active: "stack-experimental-20261213") == .none)
        // The user's own builds are not older or newer than a published stack.
        #expect(SetupChecklist.offer(newest, active: String(repeating: "a", count: 64)) == .install)
        #expect(SetupChecklist.offer(newest, active: "trial-dxmt-ci-0123-0123456789ab") == .install)

        #expect(SetupChecklist(inputs(active: "stack-experimental-asw-20261221"))[.stack]?.state == .done("Using Experimental · ASW — 21 Dec 2026."))
        #expect(SetupChecklist(inputs(active: "stack-experimental-20261201"))[.stack]?.state.detail.contains("A newer set is available") == true)
    }

    @Test func noStableReleaseSuggestsTheExperimentalChannelOnce() {
        var input = inputs(installed: false)
        input.recommended = nil
        #expect(SetupChecklist(input)[.stack]?.state.detail.contains("You can use the experimental one") == true)
        input.followsExperimental = true
        #expect(SetupChecklist(input)[.stack]?.state == .needsAction("Nothing has been published yet. Check again later."))
    }

    @Test func notProtonFloorAppliesToStacksThatRecordALowerOne() {
        var input = inputs(windows: true, requirements: .init(crossOverFound: true, rosettaReceiptFound: true, notProtonConfigured: true))
        input.crossOverRunnerBuilds = ["27.0.0.41428-fex"]
        for compatibility in [nil, WindowsCompatibility(minimum: .init(crossover: "26.3.0.39832", notproton: "1.2.8"), tested: [])] {
            input.windowsCompatibility = compatibility
            input.notProtonVersion = "1.2.9"
            #expect(SetupChecklist(input)[.windowsTools]?.state == .needsAction("NotProton 1.2.9 is too old. Update it to 1.3.0 or newer, then check again."))
            input.notProtonVersion = "1.3.0"
            #expect(SetupChecklist(input)[.windowsTools]?.state.isDone == true)
        }
    }

    @Test func missingAppleToolsBlockOnlyAPluginThatStillHasToBePrepared() {
        let noTools = WindowsSetupRequirements(crossOverFound: true, rosettaReceiptFound: true, notProtonConfigured: true, developerToolsFound: false)
        var list = SetupChecklist(inputs(windows: true, requirements: noTools))
        guard case .needsAction? = list[.developerTools]?.state else { Issue.record("expected the tools to be needed"); return }
        #expect(list[.windowsPlugin]?.state == .waiting("Finish the steps above first."))
        list = SetupChecklist(inputs(active: "stack-stable-20261206", activeHasPlugin: true, windows: true, requirements: noTools, plugin: true))
        #expect(list[.windowsPlugin]?.state.isDone == true)
        #expect(!list.needsAttention)
    }

    @Test func friendlyStackNamesFormatDatesAndVariants() {
        #expect(SetupChecklist.friendlyStackName("stack-experimental-foveation-20261210-4") == "Experimental · Foveation — 10 Dec 2026 (rev 4)")
        #expect(SetupChecklist.friendlyStackName("stack-experimental-20261207-2") == "Experimental — 7 Dec 2026 (rev 2)")
        #expect(SetupChecklist.friendlyStackName("stack-stable-20261215") == "Stable — 15 Dec 2026")
        let digest = String(repeating: "a", count: 64)
        #expect(SetupChecklist.friendlyStackName(digest) == "Shared build aaaaaaaaaaaa")
    }
}
