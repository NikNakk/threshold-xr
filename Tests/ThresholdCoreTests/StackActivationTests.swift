import Foundation
import MachO
import Testing
@testable import ThresholdCore

struct StackActivationTests {
    @Test func activatesAndRestoresOriginalFiles() async throws {
        let fixture = try Fixture()
        let receipt = try await fixture.activate()
        #expect(receipt.buildTag == fixture.tag)
        #expect(try fixture.activation.status().canRollBack)
        #expect(try LaunchAgentDefinition.load(from: fixture.serviceAgent).program == fixture.executable.path)
        #expect(MonadoInstallation.discover(context: fixture.home.context()).clientSessionVariables == [
            "XR_RUNTIME_JSON": fixture.runtime.path, "XRT_MACOS_CLIENT_COMPOSITOR": "0",
        ])
        #expect(FileProbe.exists(fixture.plugin))
        #expect(await fixture.runner.runtime == fixture.runtime.path)
        #expect(try await fixture.activation.rollback() == nil)
        try await fixture.expectRestored()
        #expect(try !fixture.activation.status().canRollBack)
    }

    @Test func discoversDevelopmentOutputsWithoutDebugSymbols() throws {
        let home = try TemporaryDirectory()
        let host = try home.write("Code/threshold-runtime/build/test/quest-host/quest_host", "host", executable: true)
        _ = try home.write("Code/threshold-runtime/build/test/quest_host.dSYM/Contents/Resources/DWARF/quest_host", "symbols", executable: true)
        let xrizer = try home.write("Code/xrizer/target/debug/libxrizer.dylib", "lib")
        let found = LocalBuildOverrides.candidates(in: home.context())
        #expect(found[.questHost]?.map { FileProbe.resolved($0).path } == [FileProbe.resolved(host).path])
        #expect(found[.xrizer]?.map(\.path) == [xrizer.path])
    }

    @Test func trialUsesCachedPinAndRestoresLocalOverrides() async throws {
        let fixture = try Fixture()
        _ = try await fixture.activation.activate(release: fixture.release, composition: nil)
        let host = try fixture.home.write("build/quest_host", "host", executable: true)
        try await fixture.activation.applyLocalBuildOverrides([.questHost: host])
        let original = try Data(contentsOf: fixture.selection)
        var base = fixture.release
        let index = try #require(base.stack.releases.firstIndex { $0.component == "xrizer" })
        let replacement = base.stack.releases[index]
        base.stack.releases[index].tag = "threshold-other"
        base.stack.releases[index].manifestSHA256 = String(repeating: "b", count: 64)
        let trial = try base.stack.trial(replacing: replacement)
        #expect(trial.releases == fixture.release.stack.releases)
        #expect(trial.channel == "local")
        #expect(trial.verified == nil)
        #expect(throws: ReleaseError.self) { try trial.trial(replacing: replacement) }
        let receipt = try await fixture.curated().activateTrial(base: base, replacing: replacement,
                                                                updatePlugin: false, uevr: nil)
        #expect(receipt.stackID == trial.id)
        #expect(try fixture.activation.localBuildOverrides()?.paths.isEmpty == true)
        try await fixture.activation.rollback()
        #expect(try Data(contentsOf: fixture.selection) == original)
        await #expect(throws: ReleaseError.self) {
            try await fixture.curated().activateTrial(base: base, replacing: replacement, updatePlugin: true, uevr: nil)
        }
        #expect(try Data(contentsOf: fixture.selection) == original)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["THRESHOLD_TEST_OVERRIDE_PLUGIN"] != nil))
    func localBuildFolderWithInstalledComponents() async throws {
        let env = ProcessInfo.processInfo.environment
        let source = URL(fileURLWithPath: try #require(env["THRESHOLD_TEST_OVERRIDE_PLUGIN"]))
        let folder = URL(fileURLWithPath: try #require(env["THRESHOLD_TEST_OVERRIDE_FOLDER"]))
        let support = source.deletingLastPathComponent().deletingLastPathComponent()
        let home = try TemporaryDirectory()
        let context = home.context()
        let activation = StackActivation(context: context)
        try NotProtonPluginInstallerTests().configureNotProton(home)
        let plugin = NotProtonPluginInstaller(context: context)
        _ = try plugin.install(from: source)
        let descriptors = try plugin.descriptorSnapshot()
        let original = try Data(contentsOf: support.appending(path: "selected-launch-stack.json"))
        let target = LaunchStack.selectedURL(home: home.url)
        try original.write(to: target)
        let inputs = support.appending(path: "NotProton/ComponentVersions")
        let store = context.home("Library/Application Support/Threshold XR/NotProton/ComponentVersions")
        let fm = FileManager.default
        try fm.createDirectory(at: store, withIntermediateDirectories: true)
        try fm.copyItem(at: inputs.appending(path: "store.json"), to: store.appending(path: "store.json"))
        let manifest = try #require(FileProbe.readJSONObject(source.appending(path: "threshold-notproton.json")))
        let refs = try #require(manifest["component_versions"] as? [String: [String: String]])
        for (role, ref) in refs {
            let relative = "packages/\(role)/" + (try #require(ref["id"]))
            let dest = store.appending(path: relative)
            try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.copyItem(at: inputs.appending(path: relative), to: dest)
        }
        let found = try await LocalBuildFolder.scan(folder, context: context)
        let native = try #require(found.native[.xrizer]?.first)
        let dll = try #require(found.windows[.xrizer]?.first)
        let previous = try #require(try activation.localBuildOverrides()).paths
        var paths = previous
        paths[.xrizer] = native
        try await activation.applyLocalBuildOverrides(paths, windows: [.xrizer: dll])
        let restarted = StackActivation(context: context)
        #expect(try restarted.localBuildOverrides()?.windows[.xrizer]?.path == dll.path)
        #expect(try restarted.localBuildOverrides()?.paths[.xrizer]?.path == native.path)
        #expect(try plugin.descriptorSnapshot() != descriptors)
        try await restarted.applyLocalBuildOverrides(previous, windows: [:])
        #expect(try plugin.descriptorSnapshot() == descriptors)
        #expect(try Data(contentsOf: target) == original)
    }

    @Test func invalidWindowsInputLeavesBothSelectionsAlone() async throws {
        let f = try Fixture()
        _ = try await f.activate()
        let descriptors = try NotProtonPluginInstaller(context: f.home.context()).descriptorSnapshot()
        let original = try Data(contentsOf: f.selection)
        let library = try f.home.write("new/libxrizer.dylib", "native")
        let dll = try f.home.write("new/vrclient_x64.dll", "not a DLL")
        await #expect(throws: ReleaseError.self) {
            try await f.activation.applyLocalBuildOverrides([.xrizer: library], windows: [.xrizer: dll])
        }
        #expect(try Data(contentsOf: f.selection) == original)
        #expect(try NotProtonPluginInstaller(context: f.home.context()).descriptorSnapshot() == descriptors)
        #expect(try f.activation.localBuildOverrides()?.windows.isEmpty == true)
    }

    @Test func restoresLegacyXrizerReceiptWithoutDiscardingStackRollback() async throws {
        let f = try Fixture()
        let receipt = try await f.activate()
        let old = try f.home.write("old/libxrizer.dylib", "old")
        try await f.activation.applyLocalBuildOverrides([.xrizer: old])
        let original = try Data(contentsOf: f.selection)
        let plugin = NotProtonPluginInstaller(context: f.home.context())
        let previous = try plugin.descriptorSnapshot()
        let library = try f.home.write("new/libxrizer.dylib", "new")
        try await f.activation.applyLocalBuildOverrides([.xrizer: library])
        var descriptor = try Data(contentsOf: f.plugin)
        descriptor.append(Data("\n# local xrizer".utf8))
        try descriptor.write(to: f.plugin)
        let journal = f.home.url.appending(path: "Library/Application Support/Threshold XR/Backups/StackActivation/receipt.json")
        var fields = try #require(FileProbe.readJSONObject(journal))
        fields["xrizer"] = [
            "checkout": f.home.url.absoluteString, "stackID": receipt.stackID,
            "previousNative": old.absoluteString, "installedNative": library.absoluteString,
            "previousDescriptors": previous.compactMap { $0?.base64EncodedString() },
            "installedDescriptors": try plugin.descriptorSnapshot().compactMap { $0?.base64EncodedString() }
        ] as [String: Any]
        try JSONSerialization.data(withJSONObject: fields).write(to: journal)
        try await f.activation.restoreXrizer()
        #expect(try Data(contentsOf: f.selection) == original)
        #expect(try plugin.descriptorSnapshot() == previous)
        #expect(try f.activation.status().xrizerCheckout == nil)
        try await f.activation.rollback()
        try await f.expectRestored()
    }

    @Test func localBuildsApplyTogetherAndRevertIndividually() async throws {
        let fixture = try Fixture()
        _ = try await fixture.activation.activate(release: fixture.release, composition: nil)
        let baseline = try Data(contentsOf: fixture.selection)
        let host = try fixture.home.write("build/bin/quest_host", "host", executable: true)
        let icd = try fixture.home.write("build/icd.json", #"{"ICD":{"library_path":"driver.dylib"}}"#)
        _ = try fixture.home.write("build/driver.dylib", "driver")

        try await fixture.activation.applyLocalBuildOverrides([.questHost: host, .kosmickrisp: icd])
        let selected = try JSONDecoder().decode(LaunchStack.self, from: Data(contentsOf: fixture.selection))
        #expect(selected.native.guestComponents["android"]?["host"] == host.path)
        #expect(selected.native.components["kk_icd"] == icd.path)
        #expect(try LaunchAgentDefinition.load(from: fixture.serviceAgent).environment["VK_DRIVER_FILES"] == icd.path)

        try await fixture.activation.applyLocalBuildOverrides([.questHost: host])
        #expect(try fixture.activation.localBuildOverrides()?.paths[.questHost]?.path == host.path)
        #expect(try LaunchAgentDefinition.load(from: fixture.serviceAgent).environment["VK_DRIVER_FILES"] != icd.path)
        try await fixture.activation.applyLocalBuildOverrides([:])
        #expect(try Data(contentsOf: fixture.selection) == baseline)
        #expect(await fixture.runner.installCalls == 1)
        try await fixture.activation.rollback()
        try await fixture.expectRestored()
    }

    @Test func localMonadoSwitchesAndRestoresTheSessionRuntime() async throws {
        let fixture = try Fixture()
        _ = try await fixture.activation.activate(release: fixture.release, composition: nil)
        let base = fixture.executable.deletingLastPathComponent().deletingLastPathComponent()
        let local = fixture.home.url.appending(path: "local-prefix")
        try FileManager.default.copyItem(at: base, to: local)
        let tag = "v25.1.0-2-gabcdef2"
        let executable = local.appending(path: "bin/monado-service")
        try Fixture.binary(tag: tag, cpu: CPU_TYPE_ARM64, type: MH_EXECUTE).write(to: executable)
        try Fixture.binary(tag: tag, cpu: CPU_TYPE_ARM64, type: MH_DYLIB)
            .write(to: local.appending(path: "lib/libopenxr_monado.dylib"))

        try await fixture.activation.applyLocalBuildOverrides([.monado: local])
        #expect(await fixture.runner.runtime == local.appending(path: "share/openxr/1/openxr_monado.json").path)
        #expect(try LaunchAgentDefinition.load(from: fixture.serviceAgent).program == executable.path)
        try await fixture.activation.applyLocalBuildOverrides([:])
        #expect(await fixture.runner.runtime == fixture.runtime.path)
        #expect(try LaunchAgentDefinition.load(from: fixture.serviceAgent).program == fixture.executable.path)
    }

    @Test(arguments: [true, false])
    func nativeCommandKeepsTheSystemRuntimeInStep(registered: Bool) async throws {
        let fixture = try Fixture()
        _ = try await fixture.activation.activate(release: fixture.release, composition: nil)
        let base = fixture.executable.deletingLastPathComponent().deletingLastPathComponent()
        let local = fixture.home.url.appending(path: "local-prefix")
        try FileManager.default.copyItem(at: base, to: local)
        let context = fixture.home.context()
        let manifest = SystemRuntimeRegistration.manifestURL(context: context)
        if registered {
            try SystemRuntimeRegistration.write(#require(OpenXRRuntimeManifest.load(fixture.runtime)), context: context)
        }
        func library() -> String? { OpenXRRuntimeManifest.load(manifest)?.libraryURL?.resolvingSymlinksInPath().path }
        func expected(_ prefix: URL) -> String? {
            registered ? prefix.appending(path: "lib/libopenxr_monado.dylib").resolvingSymlinksInPath().path : nil
        }
        func run(_ arguments: [String]) async throws {
            let command = try NativeOverrideCommand.parse(arguments, directory: fixture.home.url, home: fixture.home.url)
            #expect(try await command.run(context: context, activation: fixture.activation, output: { _ in }, log: { _ in }) == 0)
        }

        try await run(["set", "monado", local.path, "--dry-run"])
        #expect(library() == expected(base))
        try await run(["set", "monado", local.path])
        #expect(library() == expected(local))
        if registered {
            // Left behind by a version that didn't update it: repeating the command repairs it.
            try SystemRuntimeRegistration.write(#require(OpenXRRuntimeManifest.load(fixture.runtime)), context: context)
            try await run(["set", "monado", local.path])
            #expect(library() == expected(local))
        }
        await #expect(throws: NativeOverrideCommand.UsageError.self) { try await run(["set", "monado", local.path]) }
        try await run(["clear", "monado"])
        #expect(library() == expected(base))
        #expect(FileManager.default.fileExists(atPath: manifest.path) == registered, "only a registered runtime is managed")
    }

    @Test func failedSessionUpdateRestoresOriginalFilesAndLoadedService() async throws {
        let fixture = try Fixture()
        await fixture.runner.failSettingRuntime()
        await #expect(throws: ReleaseError.self) { try await fixture.activate() }
        try await fixture.expectRestored()
        #expect(try !fixture.activation.status().needsRecovery)
        #expect(try fixture.activation.status().active == nil)
    }

    @Test func failedRestorationLeavesAnInterruptedSwitchThatCanBeRecovered() async throws {
        let fixture = try Fixture()
        await fixture.runner.failSettingRuntime(times: 2)
        await #expect(throws: ReleaseError.self) { try await fixture.activate() }
        #expect(try fixture.activation.status().needsRecovery)
        try await fixture.activation.rollback()
        try await fixture.expectRestored()
        #expect(try !fixture.activation.status().needsRecovery)
    }

    @Test func compatiblePreparedRoutesSurviveActivationAndRollback() async throws {
        for native in [false, true] {
            let fixture = try Fixture()
            var document = try PreparedWindowsXRProfileTests.fixture(fixture.home, native: native)
            document["monado_build_tag"] = fixture.tag
            let bytes = try JSONSerialization.data(withJSONObject: document)
            try bytes.write(to: fixture.selection)
            let key = native ? "steam_play" : "windows_xr"
            let original = try JSONDecoder().decode([String: StackJSON].self, from: bytes)
            _ = try await fixture.activation.activate(release: fixture.release, composition: nil)
            let selected = try JSONDecoder().decode(LaunchStack.self, from: Data(contentsOf: fixture.selection))
            #expect(selected.extra[key] == original[key])
            #expect(selected.extra["native_stack_id"] == .string(fixture.release.id))
            #expect(selected.native.runtimeJSON == fixture.runtime.path)
            try await fixture.activation.rollback()
            #expect(try Data(contentsOf: fixture.selection) == bytes)
        }
    }

    @Test func invalidPreparedRoutesStopBeforeServiceChanges() async throws {
        let fixture = try Fixture()
        var document = try PreparedWindowsXRProfileTests.fixture(fixture.home)
        for tampered in [false, true] {
            if tampered {
                document["monado_build_tag"] = fixture.tag
                try fixture.home.write("wine/bin/wine", "changed")
            }
            let bytes = try JSONSerialization.data(withJSONObject: document)
            try bytes.write(to: fixture.selection)
            await #expect(throws: ReleaseError.self) {
                try await fixture.activation.activate(release: fixture.release, composition: nil)
            }
            #expect(await fixture.runner.installCalls == 0)
            #expect(try Data(contentsOf: fixture.selection) == bytes)
            #expect(try !fixture.activation.status().canRollBack)
        }
    }

    @Test func preparedRouteHiddenInLocalBuildBaseSurvivesCompatibleSwitchAndBlocksMismatch() async throws {
        let fixture = try Fixture()
        var base = try PreparedWindowsXRProfileTests.fixture(fixture.home)
        base["monado_build_tag"] = "v25.1.0-other"
        let incompatible = try JSONSerialization.data(withJSONObject: [
            "schema": "threshold-xr/launch-stack-1",
            "id": "overridden",
            "monado_build_tag": fixture.tag,
            "local_build_base": base,
        ])
        try incompatible.write(to: fixture.selection)
        await #expect(throws: ReleaseError.self) {
            try await fixture.activation.activate(release: fixture.release, composition: nil)
        }
        #expect(await fixture.runner.installCalls == 0)

        base["monado_build_tag"] = fixture.tag
        let originalBase = try JSONDecoder().decode([String: StackJSON].self, from: try JSONSerialization.data(withJSONObject: base))
        let compatible = try JSONSerialization.data(withJSONObject: [
            "schema": "threshold-xr/launch-stack-1",
            "id": "overridden",
            "monado_build_tag": "v25.1.0-local-override",
            "local_build_base": base,
        ])
        try compatible.write(to: fixture.selection)
        _ = try await fixture.activation.activate(release: fixture.release, composition: nil)
        let selected = try JSONDecoder().decode(LaunchStack.self, from: Data(contentsOf: fixture.selection))
        #expect(selected.extra["windows_xr"] == originalBase["windows_xr"])
        #expect(selected.extra["native_stack_id"] == .string(fixture.release.id))
    }

    @Test func failureAfterPluginPublicationRestoresBothDescriptors() async throws {
        let fixture = try Fixture()
        let installer = NotProtonPluginInstaller(context: fixture.home.context())
        _ = try installer.install(from: fixture.composition)
        for url in installer.descriptorURLs {
            var data = try Data(contentsOf: url)
            data.append(Data("\n# prior configuration".utf8))
            try data.write(to: url)
        }
        let originals = try installer.descriptorSnapshot()
        await fixture.runner.simulateRunningService(failingStarts: 1)
        await #expect(throws: ReleaseError.self) { try await fixture.activate() }
        #expect(await fixture.runner.startCalls == 2)
        #expect(await fixture.runner.serviceRunning)
        #expect(try installer.descriptorSnapshot() == originals)
        #expect(try String(contentsOf: fixture.selection, encoding: .utf8) == "previous")
        #expect(try !fixture.activation.status().needsRecovery)
    }

    @Test func interruptedRecoveryCanResumeFromDiskAfterPublication() async throws {
        let fixture = try Fixture()
        await fixture.runner.simulateRunningService(failingStarts: 2)
        await #expect(throws: ReleaseError.self) { try await fixture.activate() }
        let restarted = StackActivation(context: fixture.home.context(), runner: fixture.runner)
        #expect(try restarted.status().needsRecovery)
        await #expect(throws: ReleaseError.self) {
            try await restarted.activate(release: fixture.release, composition: fixture.composition)
        }
        #expect(await fixture.runner.installCalls == 1)
        try await restarted.rollback()
        try await fixture.expectRestored()
        #expect(await fixture.runner.serviceRunning)
        #expect(try !restarted.status().canRollBack)
    }

    @Test func restartedAppRecoversBetweenDescriptorWritesAndReleasesCandidatePins() async throws {
        let fixture = try Fixture()
        _ = try await fixture.activate()
        let installer = NotProtonPluginInstaller(context: fixture.home.context())
        let journal = fixture.selection.deletingLastPathComponent().appending(path: "Backups/StackActivation/receipt.json")
        let published = try #require(FileProbe.readJSONObject(journal))
        let prior = try #require(published["previous"] as? [String: Any])
        let snapshot = try #require(prior["snapshot"] as? [String: Any])
        // Model a process exit after writing variants but before publishing the plugin.
        try FileManager.default.removeItem(at: fixture.plugin)
        let pending: [String: Any] = [
            "pending": snapshot, "retainedPackages": [["host": ["id": "abandoned-candidate"]]]
        ]
        try JSONSerialization.data(withJSONObject: pending).write(to: journal, options: .atomic)
        let restarted = StackActivation(context: fixture.home.context(), runner: fixture.runner)
        #expect(try restarted.status().needsRecovery)
        #expect(try installer.descriptorSnapshot()[0] != nil)
        try await restarted.rollback()
        try await fixture.expectRestored()
        #expect(try !restarted.status().needsRecovery)
        #expect(try !String(contentsOf: journal, encoding: .utf8).contains("abandoned-candidate"))
    }

    @Test func failedRollbackRestoresActiveStackAndCanBeRetried() async throws {
        let fixture = try Fixture()
        let receipt = try await fixture.activate()
        let selection = try Data(contentsOf: fixture.selection)
        let installer = NotProtonPluginInstaller(context: fixture.home.context())
        let descriptors = try installer.descriptorSnapshot()
        await fixture.runner.failSettingRuntime()
        await #expect(throws: ReleaseError.self) { try await fixture.activation.rollback() }
        let status = try fixture.activation.status()
        #expect(status.active?.stackID == receipt.stackID)
        #expect(status.canRollBack && !status.needsRecovery)
        #expect(try Data(contentsOf: fixture.selection) == selection)
        #expect(try installer.descriptorSnapshot() == descriptors)
        #expect(await fixture.runner.runtime == fixture.runtime.path)
        try await fixture.activation.rollback()
        try await fixture.expectRestored()
    }

    @Test func rejectsDifferentWindowsTagBeforeChangingAgents() async throws {
        let fixture = try Fixture(windowsTag: "v25.1.0-10-gb123456")
        await #expect(throws: ReleaseError.self) { try await fixture.activate() }
        try await fixture.expectRestored()
        #expect(await fixture.runner.installCalls == 0)
    }

    @Test func nativeOnlyActivationLeavesTheWindowsPluginAlone() async throws {
        let fixture = try Fixture()
        let receipt = try await fixture.activation.activate(release: fixture.release, composition: nil)
        #expect(receipt.composition == nil)
        #expect(!FileProbe.exists(fixture.plugin))
        #expect(try LaunchAgentDefinition.load(from: fixture.serviceAgent).program == fixture.executable.path)
        #expect(await fixture.runner.runtime == fixture.runtime.path)
        try await fixture.activation.rollback()
        try await fixture.expectRestored()
    }

    @Test func activationUsesTheSelectedDriverForMissingAndManagedPaths() async throws {
        for oldPath in ["/missing/MoltenVK_icd.json", "managed"] {
            let fixture = try Fixture()
            let managed = ReleaseInstaller.defaultRoot(home: fixture.home.url)
                .appending(path: "kosmickrisp/older/icd.json")
            try FileManager.default.createDirectory(at: managed.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(#"{"ICD":{"library_path":"old.dylib"}}"#.utf8).write(to: managed)
            try Data().write(to: managed.deletingLastPathComponent().appending(path: "old.dylib"))
            var agent = try LaunchAgentDefinition.load(from: fixture.serviceAgent)
            agent.environment["VK_DRIVER_FILES"] = oldPath == "managed" ? managed.path : oldPath
            agent.environment["VK_ICD_FILENAMES"] = "/also/missing.json"
            let original = try agent.serialized()
            try original.write(to: fixture.serviceAgent)
            _ = try await fixture.activation.activate(release: fixture.release, composition: nil)
            let selected = try JSONDecoder().decode(LaunchStack.self, from: Data(contentsOf: fixture.selection))
            let activated = try LaunchAgentDefinition.load(from: fixture.serviceAgent)
            #expect(activated.environment["VK_DRIVER_FILES"] == selected.native.components["kk_icd"])
            #expect(activated.environment["VK_ICD_FILENAMES"] == nil)
            #expect(activated.environment["SETTING"] == "preserved")
            try await fixture.activation.rollback()
            #expect(try Data(contentsOf: fixture.serviceAgent) == original)
        }
    }

    @Test func activationPreservesAUsableExplicitDriverOverride() async throws {
        let fixture = try Fixture()
        let manifest = try fixture.home.write("MoltenVK/MoltenVK_icd.json", #"{"ICD":{"library_path":"libMoltenVK.dylib"}}"#)
        _ = try fixture.home.write("MoltenVK/libMoltenVK.dylib", "fixture")
        var agent = try LaunchAgentDefinition.load(from: fixture.serviceAgent)
        agent.environment["VK_DRIVER_FILES"] = manifest.path
        try agent.serialized().write(to: fixture.serviceAgent)
        _ = try await fixture.activation.activate(release: fixture.release, composition: nil)
        #expect(try LaunchAgentDefinition.load(from: fixture.serviceAgent).environment["VK_DRIVER_FILES"] == manifest.path)
    }

    @Test func olderMacOSUsesTheMoltenVKBesideMonadoUntilItIsUpdated() async throws {
        let fixture = try Fixture()
        let older = StackActivation(context: fixture.home.context(runsKosmicKrisp: false), runner: fixture.runner)
        let original = try Data(contentsOf: fixture.serviceAgent)
        // Published before MoltenVK was included.
        let error = await #expect(throws: ReleaseError.self) { try await older.activate(release: fixture.release, composition: nil) }
        #expect(error?.localizedDescription.contains("need macOS 26 or later") == true)
        #expect(try Data(contentsOf: fixture.serviceAgent) == original)

        let prefix = "Library/Application Support/Threshold XR/Components/monado/test/macos-arm64"
        let manifest = try fixture.home.write("\(prefix)/share/vulkan/icd.d/MoltenVK_icd.json",
                                              #"{"ICD":{"library_path":"../../../lib/libMoltenVK.dylib"}}"#)
        _ = try fixture.home.write("\(prefix)/lib/libMoltenVK.dylib", "fixture")
        try LaunchStackTests.recordInventories(fixture.release.stack, root: ReleaseInstaller.defaultRoot(home: fixture.home.url))
        func driver() throws -> String? { try LaunchAgentDefinition.load(from: fixture.serviceAgent).environment["VK_DRIVER_FILES"] }
        _ = try await older.activate(release: fixture.release, composition: nil)
        #expect(try driver().map { FileProbe.resolved(URL(fileURLWithPath: $0)).path } == FileProbe.resolved(manifest).path)
        let environment = try LaunchAgentDefinition.load(from: fixture.serviceAgent).environment
        #expect(MacGraphics.isOutdated(serviceEnvironment: environment, runtimeManifest: fixture.runtime.path, runsKosmicKrisp: true))
        #expect(!MacGraphics.isOutdated(serviceEnvironment: environment, runtimeManifest: fixture.runtime.path, runsKosmicKrisp: false))

        // The same components after macOS is updated.
        _ = try await fixture.activation.activate(release: fixture.release, composition: nil)
        let selected = try JSONDecoder().decode(LaunchStack.self, from: Data(contentsOf: fixture.selection))
        #expect(try driver() == selected.native.components["kk_icd"])
    }

    @Test func macOSVersionsAreToldApart() {
        // An app built with an earlier SDK is told macOS 26 is 16.
        #expect([14, 15, 16, 26, 27].map { MacGraphics.runsKosmicKrisp(major: $0) } == [false, false, true, true, true])
    }

    @Test func publishedStackKeepsTheRuntimeHostsAlreadySelected() async throws {
        let fixture = try Fixture()
        let host = fixture.home.url.appending(path: "runtime/bin/alyx_host")
        try FileManager.default.createDirectory(at: host.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("#!/bin/sh\n".utf8).write(to: host)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: host.path)
        let previous = LaunchStack(id: "local", monadoBuildTag: fixture.tag, native: .init(
            components: [:], runtimeJSON: "/prior.json",
            guestComponents: ["linux": ["host": host.path], "android": ["host": "/missing/quest_host"]]))
        try previous.write(to: fixture.selection)
        _ = try await fixture.activation.activate(release: fixture.release, composition: nil)
        let selected = try JSONDecoder().decode(LaunchStack.self, from: Data(contentsOf: fixture.selection))
        #expect(selected.native.guestComponents["linux"]?["host"] == host.path)
        #expect(selected.native.guestComponents["android"]?["host"] == nil, "a host that no longer exists is dropped")
        #expect(selected.native.runtimeJSON == fixture.runtime.path)
    }

    @Test func releasedRunnerGetsTheProfilesOfTheRunnerItReplaces() async throws {
        let fixture = try Fixture()
        let root = ReleaseInstaller.defaultRoot(home: fixture.home.url)
        func write(_ path: String, _ text: String, in base: URL, executable: Bool = false) throws -> URL {
            let url = base.appending(path: path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url)
            if executable { try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path) }
            return url
        }
        let profile = #"{"schema":"threshold-runtime/app-profile-1","id":"demo","title":"Demo","guest":"linux","components":{},"shared_components":["host"],"linux":{"root":"/root","libs":"/libs"}}"#
        let oldRunner = try write("Code/threshold-runtime/bin/threshold-run", "runner", in: fixture.home.url, executable: true)
        _ = try write("Code/threshold-runtime/profiles/demo.json", profile, in: fixture.home.url)
        try LaunchStack(id: "local", monadoBuildTag: fixture.tag, native: .init(components: [:], runtimeJSON: "/prior.json"),
                        frameworkRunner: oldRunner.path).write(to: fixture.selection)

        let manifest = ComponentRelease(schema: "threshold-xr/release-1", component: "threshold-runtime", version: "test",
            repository: "NikNakk/threshold-runtime", commit: String(repeating: "a", count: 40), built: "2026-12-07T10:00:00Z",
            workflowRun: "https://github.com/NikNakk/threshold-runtime/actions/runs/1",
            provides: ["android_host": "bin/quest_host", "linux_host": "bin/alyx_host", "apk_backed": "1",
                       "framework_runner": "bin/threshold-run"],
            artifacts: [.init(name: "threshold-runtime-test-macos-arm64.tar.xz", platform: "macos-arm64",
                sha256: String(repeating: "a", count: 64), size: 100, role: "native-hosts")])
        let bytes = try JSONEncoder().encode(manifest)
        _ = try write("threshold-runtime/test/threshold-release.json", String(decoding: bytes, as: UTF8.self), in: root)
        for name in ["quest_host", "alyx_host", "threshold-run"] {
            _ = try write("threshold-runtime/test/macos-arm64/bin/\(name)", "binary", in: root, executable: true)
        }
        _ = try write("kosmickrisp/test/macos-arm64/zink/src/egl/libEGL.dylib", "egl", in: root)
        var release = fixture.release
        release.stack.releases.append(.init(component: "threshold-runtime", repository: manifest.repository,
            tag: "threshold-test", manifestSHA256: ReleaseRepository.digest(bytes)))

        try LaunchStackTests.recordInventories(release.stack, root: root)
        _ = try await fixture.activation.activate(release: release, composition: nil)
        let profiles = fixture.home.url.appending(path: "Library/Application Support/Threshold XR/Profiles")
        #expect(FileManager.default.fileExists(atPath: profiles.appending(path: "demo.json").path))
        let selected = try JSONDecoder().decode(LaunchStack.self, from: Data(contentsOf: fixture.selection))
        #expect(selected.frameworkRunner == root.appending(path: "threshold-runtime/test/macos-arm64/bin/threshold-run").path)
        #expect(ApplicationEditing.profileDirectory(context: fixture.home.context()).path == profiles.path)
    }

    /// Exercise the real installer and activation journal without touching the user's launchd domain.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["THRESHOLD_TEST_INSTALL_STACK"] != nil))
    func cleanPublishedInstallAndRollback() async throws {
        let environment = ProcessInfo.processInfo.environment
        let path = try #require(environment["THRESHOLD_TEST_INSTALL_STACK"])
        let stack = try JSONDecoder().decode(ReleaseStack.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
        let home = try TemporaryDirectory()
        let context = home.context()
        let service = context.home("Library/LaunchAgents/\(MonadoInstallation.serviceLabel).plist")
        let client = context.home("Library/LaunchAgents/\(MonadoInstallation.clientEnvironmentLabel).plist")
        let selection = LaunchStack.selectedURL(home: home.url)
        let runner = Runner(serviceAgent: service, clientAgent: client, clean: true)
        let installer = ReleaseInstaller(root: ReleaseInstaller.defaultRoot(home: home.url))
        let activation = StackActivation(context: context, runner: runner)
        let setup = CuratedStackSetup(context: context, installer: installer, activation: activation)
        let channel = try #require(PublishedStack.Channel(rawValue: stack.channel))
        let published = PublishedStack(stack: stack, channel: channel, publishedAt: nil)
        let outcome = try await setup.installAndActivate(published)
        #expect(outcome.downloaded)
        #expect(!outcome.windowsPluginUpdated)
        let original = try Data(contentsOf: selection)
        let selected = try JSONDecoder().decode(LaunchStack.self, from: original)
        #expect(selected.id == stack.id)
        #expect(await runner.runtime == selected.native.runtimeJSON)
        #expect(try LaunchAgentDefinition.load(from: service).environment["VK_DRIVER_FILES"] == selected.native.components["kk_icd"])
        if let bin = environment["THRESHOLD_TEST_HOST_BIN"] {
            let directory = URL(fileURLWithPath: bin)
            try await activation.applyLocalBuildOverrides([.questHost: directory.appending(path: "quest_host"),
                                                          .alyxHost: directory.appending(path: "alyx_host")])
            let updated = try JSONDecoder().decode(LaunchStack.self, from: Data(contentsOf: selection))
            #expect(updated.native.guestComponents["android"]?["host"] == directory.appending(path: "quest_host").path)
            #expect(updated.native.guestComponents["linux"]?["host"] == directory.appending(path: "alyx_host").path)
            try await activation.applyLocalBuildOverrides([:])
            #expect(try Data(contentsOf: selection) == original)
        }
        let profile = try home.write("Library/Application Support/Threshold XR/Profiles/saved.json", "user data")
        for attempt in 0...1 {
            if attempt == 1 {
                let reinstall = try await setup.installAndActivate(published)
                #expect(!reinstall.downloaded)
                #expect(try Data(contentsOf: selection) == original)
            }
            let restarted = StackActivation(context: context, runner: runner)
            #expect(try restarted.status().canRollBack)
            #expect(try await restarted.rollback() == nil)
            #expect(try !restarted.status().needsRecovery)
            #expect(try !restarted.status().canRollBack)
            for path in [service, client, selection] { #expect(!FileProbe.exists(path)) }
            #expect(await runner.runtime == "")
            #expect(await !runner.serviceLoaded)
            #expect(await !runner.clientLoaded)
            #expect(try Data(contentsOf: profile) == Data("user data".utf8))
        }
    }

    @Test func cachedStackRejectsChangedFilesBeforeSwitching() async throws {
        let fixture = try Fixture()
        try fixture.recordInstalledStack(fixture.release.stack)
        let root = ReleaseInstaller.defaultRoot(home: fixture.home.url)
        let library = root.appending(path: "xrizer/test/macos-arm64/libxrizer.dylib")
        try Data("changed".utf8).write(to: library)
        await #expect(throws: ReleaseError.self) {
            try await fixture.curated().installAndActivate(
                PublishedStack(stack: fixture.release.stack, channel: .experimental, publishedAt: nil))
        }
        #expect(await fixture.runner.installCalls == 0)
        #expect(try !fixture.activation.status().canRollBack)
        try await fixture.expectRestored()
    }

    @Test func curatedSetupActivatesAnInstalledStackWithoutDownloading() async throws {
        let fixture = try Fixture()
        try fixture.recordInstalledStack(fixture.release.stack)
        let outcome = try await fixture.curated().installAndActivate(
            PublishedStack(stack: fixture.release.stack, channel: .stable, publishedAt: nil))
        #expect(!outcome.downloaded)
        #expect(!outcome.windowsPluginUpdated)
        #expect(outcome.receipt.buildTag == fixture.tag)
        #expect(try fixture.activation.status().canRollBack)
        try await fixture.activation.rollback()
        try await fixture.expectRestored()
    }

    @Test func requestedWindowsCompositionFailureDoesNotSwitchNativeStack() async throws {
        let fixture = try Fixture()
        try fixture.recordInstalledStack(fixture.release.stack)
        // The configured runner is present, but this release lacks the Windows bridge.
        await #expect(throws: ReleaseError.self) {
            try await fixture.curated().installAndActivate(
                PublishedStack(stack: fixture.release.stack, channel: .stable, publishedAt: nil),
                autoComposeWindowsPlugin: true)
        }
        #expect(await fixture.runner.installCalls == 0)
        #expect(try !fixture.activation.status().canRollBack)
        try await fixture.expectRestored()
    }

    @Test func existingPluginPreventsNativeOnlyReleaseSwitchAndPreservesRollback() async throws {
        let fixture = try Fixture()
        _ = try await fixture.activate()
        let before = try Data(contentsOf: fixture.plugin)
        let selected = try Data(contentsOf: fixture.selection)
        // A stale UI preference must not let a previously installed plugin fall behind.
        await #expect(throws: ReleaseError.self) {
            try await fixture.curated().activateInstalled(fixture.release, autoComposeWindowsPlugin: false, uevr: nil)
        }
        // Direct callers must also respect the check under the activation lock.
        await #expect(throws: ReleaseError.self) {
            try await fixture.activation.activate(release: fixture.release, composition: nil)
        }
        #expect(try Data(contentsOf: fixture.plugin) == before)
        #expect(try Data(contentsOf: fixture.selection) == selected)
        #expect(await fixture.runner.installCalls == 1)
        try await fixture.activation.rollback()
        try await fixture.expectRestored()
    }

    @Test func curatedSetupRefusesADifferentStackWithTheSameID() async throws {
        let fixture = try Fixture()
        try fixture.recordInstalledStack(fixture.release.stack)
        var changed = fixture.release.stack
        changed.releases[0].manifestSHA256 = String(repeating: "0", count: 64)
        await #expect(throws: ReleaseError.self) {
            try await fixture.curated().installAndActivate(PublishedStack(stack: changed, channel: .stable, publishedAt: nil))
        }
        #expect(await fixture.runner.installCalls == 0)
        try await fixture.expectRestored()
    }

    private struct Fixture {
        let home: TemporaryDirectory
        let release: InstalledReleaseStack
        let executable: URL
        let runtime: URL
        let composition: URL
        let serviceAgent: URL
        let clientAgent: URL
        let selection: URL
        let plugin: URL
        let oldService: String
        let oldClient: String
        let runner: Runner
        let activation: StackActivation
        let tag = "v25.1.0-1-gabcdef1"

        init(windowsTag: String? = nil) throws {
            home = try TemporaryDirectory()
            let rootURL = ReleaseInstaller.defaultRoot(home: home.url)
            try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
            let releaseFixture = try TemporaryDirectory()
            release = try LaunchStackTests.installed(releaseFixture)
            for name in ["monado", "xrizer", "kosmickrisp"] {
                try FileManager.default.moveItem(at: releaseFixture.url.appending(path: name), to: rootURL.appending(path: name))
            }
            let monadoURL = rootURL.appending(path: "monado/test/macos-arm64")
            // Use the installer’s root rather than assuming the release layout below Application Support.
            executable = monadoURL.appending(path: "bin/monado-service")
            let bin = executable.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
            try Self.binary(tag: tag, cpu: CPU_TYPE_ARM64, type: MH_EXECUTE).write(to: executable)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
            let helper = bin.appending(path: "monado-service-xpc-control")
            try Data().write(to: helper)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: helper.path)
            runtime = monadoURL.appending(path: "share/openxr/1/openxr_monado.json")
            try Self.binary(tag: tag, cpu: CPU_TYPE_ARM64, type: MH_DYLIB)
                .write(to: monadoURL.appending(path: "lib/libopenxr_monado.dylib"))
            try LaunchStackTests.recordInventories(release.stack, root: rootURL)
            let pluginFixture = NotProtonPluginInstallerTests()
            try pluginFixture.configureNotProton(home)
            composition = try pluginFixture.makeComposition(home)
            try Self.binary(tag: windowsTag ?? tag, cpu: CPU_TYPE_X86_64, type: MH_DYLIB)
                .write(to: home.url.appending(path: "monado/libmonado.dylib"))
            let agentPrefix = "Library/LaunchAgents/"
            oldService = """
                <plist version="1.0"><dict><key>Label</key><string>org.freedesktop.monado.service</string>
                <key>Program</key><string>/old/monado-service</string>
                <key>EnvironmentVariables</key><dict><key>SETTING</key><string>preserved</string></dict></dict></plist>
                """
            oldClient = """
                <plist version="1.0"><dict><key>Label</key><string>org.freedesktop.monado.client-environment</string>
                <key>RunAtLoad</key><true/><key>ProgramArguments</key><array><string>/bin/sh</string><string>-c</string>
                <string>/bin/launchctl setenv XR_RUNTIME_JSON /old/runtime.json &amp;&amp; /bin/launchctl setenv XRT_MACOS_CLIENT_COMPOSITOR 0</string>
                </array></dict></plist>
                """
            serviceAgent = try home.write(agentPrefix + "org.freedesktop.monado.service.plist", oldService)
            clientAgent = try home.write(agentPrefix + "org.freedesktop.monado.client-environment.plist", oldClient)
            selection = try home.write("Library/Application Support/Threshold XR/selected-launch-stack.json", "previous")
            plugin = home.url.appending(path: "Library/Application Support/notproton/plugins/threshold-xr.conf")
            runner = Runner(serviceAgent: serviceAgent, clientAgent: clientAgent)
            activation = StackActivation(context: home.context(), runner: runner)
        }

        static func binary(tag: String, cpu: cpu_type_t, type: Int32) -> Data {
            var header = mach_header_64(magic: MH_MAGIC_64, cputype: cpu, cpusubtype: 0,
                                        filetype: UInt32(type), ncmds: 0, sizeofcmds: 0, flags: 0, reserved: 0)
            var data = withUnsafeBytes(of: &header) { Data($0) }
            data.append(contentsOf: tag.utf8)
            data.append(0)
            return data
        }

        func recordInstalledStack(_ stack: ReleaseStack) throws {
            let directory = ReleaseInstaller.defaultRoot(home: home.url).appending(path: "Stacks/\(stack.id)")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try JSONEncoder().encode(stack).write(to: directory.appending(path: "stack.json"))
        }

        func curated() -> CuratedStackSetup {
            struct Offline: ReleaseDownloading {
                func download(_ url: URL, to destination: URL, maximumSize: Int64) async throws {
                    throw ReleaseError.invalid("No network in tests")
                }
            }
            return CuratedStackSetup(context: home.context(),
                                     installer: ReleaseInstaller(root: ReleaseInstaller.defaultRoot(home: home.url), downloader: Offline()),
                                     activation: activation)
        }

        func activate() async throws -> StackActivation.Receipt {
            try await activation.activate(release: release, composition: composition)
        }

        func expectRestored() async throws {
            #expect(try String(contentsOf: serviceAgent, encoding: .utf8) == oldService)
            #expect(try String(contentsOf: clientAgent, encoding: .utf8) == oldClient)
            #expect(try String(contentsOf: selection, encoding: .utf8) == "previous")
            #expect(!FileProbe.exists(plugin))
            #expect(try NotProtonPluginInstaller(context: home.context()).descriptorSnapshot() == [nil, nil])
            #expect(await runner.runtime == "/prior/session-override.json")
            #expect(await runner.serviceLoaded)
            #expect(await runner.clientLoaded)
        }
    }

    private actor Runner: CommandRunning {
        let serviceAgent: URL
        let clientAgent: URL
        var runtime = "/prior/session-override.json"
        var installCalls = 0
        var serviceRunning = false
        var startCalls = 0
        private var startFailures = 0

        func simulateRunningService(failingStarts: Int) {
            serviceRunning = true
            startFailures = failingStarts
        }
        var serviceLoaded = true
        var clientLoaded = true
        private var setenvFailures = 0

        init(serviceAgent: URL, clientAgent: URL, clean: Bool = false) {
            if clean {
                serviceLoaded = false
                clientLoaded = false
                runtime = ""
            }
            self.serviceAgent = serviceAgent
            self.clientAgent = clientAgent
        }

        func failSettingRuntime(times: Int = 1) { setenvFailures = times }

        func run(_ command: String, arguments: [String], timeout: TimeInterval) async throws -> CommandResult {
            if arguments == ["install"] {
                installCalls += 1
                try FileManager.default.createDirectory(at: serviceAgent.deletingLastPathComponent(), withIntermediateDirectories: true)
                var plist = try FileProbe.exists(serviceAgent) ? LaunchAgentDefinition.load(from: serviceAgent)
                    : LaunchAgentDefinition(url: serviceAgent, raw: ["Label": .string(MonadoInstallation.serviceLabel)])
                let executable = URL(fileURLWithPath: command).deletingLastPathComponent().appending(path: "monado-service")
                plist.raw["Program"] = .string(executable.path)
                try plist.serialized().write(to: serviceAgent)
                serviceLoaded = true
                return .init(exitCode: 0)
            }
            let service = arguments[1].hasSuffix(MonadoInstallation.serviceLabel)
            let client = arguments[1].hasSuffix(MonadoInstallation.clientEnvironmentLabel)
            switch arguments[0] {
            case "print":
                guard (service && serviceLoaded) || (client && clientLoaded) else { return .init(exitCode: 113) }
                let path = service ? serviceAgent : clientAgent
                let program = try LaunchAgentDefinition.load(from: path).program ?? ""
                return .init(exitCode: 0, standardOutput: """
                    \(arguments[1]) = {
                        path = \(path.path)
                        program = \(program)
                        \(service && serviceRunning ? "state = running\npid = 1234" : "state = not running")
                        runs = 1
                        last exit code = 0
                    }
                    """)
            case "getenv":
                return .init(exitCode: 0, standardOutput: arguments[1] == "XR_RUNTIME_JSON" ? runtime + "\n" : "0\n")
            case "unsetenv":
                if arguments[1] == "XR_RUNTIME_JSON" { runtime = "" }
            case "setenv":
                guard arguments[1] == "XR_RUNTIME_JSON" else { return .init(exitCode: 0) }
                if setenvFailures > 0 {
                    setenvFailures -= 1
                    return .init(exitCode: 1, standardError: "Injected failure")
                }
                runtime = arguments[2]
            case "kickstart":
                startCalls += 1
                if startFailures > 0 {
                    startFailures -= 1
                    return .init(exitCode: 1, standardError: "Injected service start failure")
                }
                serviceRunning = true
            case "bootout":
                if service { serviceLoaded = false; serviceRunning = false }
                if client { clientLoaded = false }
            case "bootstrap":
                if arguments[2] == serviceAgent.path { serviceLoaded = true }
                if arguments[2] == clientAgent.path { clientLoaded = true }
            default: return .init(exitCode: 1)
            }
            return .init(exitCode: 0)
        }
    }
}

/// The `threshold-xr-service notproton` command drives the same activation as the app's Apply Changes.
extension StackActivationTests {
    private func command(_ args: [String], _ f: Fixture) throws -> NotProtonOverrideCommand {
        try NotProtonOverrideCommand.parse(args, directory: f.home.url, home: f.home.url)
    }

    @Test func overrideCommandListsAndRefusesInvalidBuildsWithoutChangingAnything() async throws {
        let f = try Fixture()
        _ = try await f.activate()
        let context = f.home.context()
        let plugin = NotProtonPluginInstaller(context: context)
        let descriptors = try plugin.descriptorSnapshot()
        let original = try Data(contentsOf: f.selection)
        let out = CommandOutput()
        #expect(try await command(["list"], f).run(context: context, activation: f.activation,
                                                   output: out.append, log: { _ in }) == 0)
        #expect(out.value.hasPrefix("No Windows overrides"))
        await #expect(throws: NotProtonOverrideCommand.UsageError.self) {
            _ = try await command(["clear", "--all"], f).run(context: context, activation: f.activation, output: { _ in }, log: { _ in })
        }
        await #expect(throws: NotProtonOverrideCommand.UsageError.self) {
            _ = try await command(["set", "bridge", "missing"], f).run(context: context, activation: f.activation, output: { _ in }, log: { _ in })
        }

        _ = try f.home.write("xrizer/bin/vrclient_x64.dll", "not a DLL")
        let dry = CommandOutput(), notes = CommandOutput()
        #expect(try await command(["set", "xrizer", "xrizer", "--dry-run"], f)
            .run(context: context, activation: f.activation, output: dry.append, log: notes.append) == 0)
        #expect(dry.value.contains("(dry run)") && dry.value.contains("xrizer"))
        #expect(notes.value.contains("no bin/vrclient.dll"))

        await #expect(throws: ReleaseError.self) {
            _ = try await command(["set", "xrizer", "xrizer"], f).run(context: context, activation: f.activation, output: { _ in }, log: { _ in })
        }
        #expect(try Data(contentsOf: f.selection) == original)
        #expect(try plugin.descriptorSnapshot() == descriptors)
        #expect(try f.activation.localBuildOverrides()?.windows.isEmpty == true)
    }

    /// Run with the same variables as `localBuildFolderWithInstalledComponents`, plus
    /// THRESHOLD_TEST_OVERRIDE_XRIZER: an xrizer folder holding bin/vrclient_x64.dll and bin/vrclient.dll.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["THRESHOLD_TEST_OVERRIDE_XRIZER"] != nil))
    func overrideCommandSetsReappliesAndClearsWindowsBuilds() async throws {
        let env = ProcessInfo.processInfo.environment
        let source = URL(fileURLWithPath: try #require(env["THRESHOLD_TEST_OVERRIDE_PLUGIN"]))
        let xrizer = try #require(env["THRESHOLD_TEST_OVERRIDE_XRIZER"])
        let support = source.deletingLastPathComponent().deletingLastPathComponent()
        let home = try TemporaryDirectory()
        let context = home.context()
        try NotProtonPluginInstallerTests().configureNotProton(home)
        let plugin = NotProtonPluginInstaller(context: context)
        _ = try plugin.install(from: source)
        let descriptors = try plugin.descriptorSnapshot()
        try Data(contentsOf: support.appending(path: "selected-launch-stack.json")).write(to: LaunchStack.selectedURL(home: home.url))
        let inputs = support.appending(path: "NotProton/ComponentVersions")
        let store = context.home("Library/Application Support/Threshold XR/NotProton/ComponentVersions")
        let fm = FileManager.default
        try fm.createDirectory(at: store, withIntermediateDirectories: true)
        try fm.copyItem(at: inputs.appending(path: "store.json"), to: store.appending(path: "store.json"))
        let manifest = try #require(FileProbe.readJSONObject(source.appending(path: "threshold-notproton.json")))
        for (role, ref) in try #require(manifest["component_versions"] as? [String: [String: String]]) {
            let relative = "packages/\(role)/" + (try #require(ref["id"]))
            try fm.createDirectory(at: store.appending(path: relative).deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.copyItem(at: inputs.appending(path: relative), to: store.appending(path: relative))
        }
        func run(_ args: [String]) async throws -> String {
            let out = CommandOutput()
            let parsed = try NotProtonOverrideCommand.parse(args + ["--home", home.url.path], directory: home.url, home: home.url)
            #expect(try await parsed.run(context: context, output: out.append, log: { _ in }) == 0)
            return out.value
        }
        _ = try await run(["set", "xrizer", xrizer])
        let applied = try plugin.descriptorSnapshot()
        #expect(applied != descriptors)
        #expect(try StackActivation(context: context).localBuildOverrides()?.windows[.xrizer]?.path == URL(fileURLWithPath: xrizer).standardizedFileURL.path)
        #expect(try await run(["list"]).contains("xrizer"))
        let root = try plugin.activeComposition(descriptors: applied)
        #expect(FileProbe.exists(root.appending(path: "openvr/bin/vrclient.dll")))
        #expect(try await run(["reapply"]).hasPrefix("Reapplying 1 Windows override"))
        _ = try await run(["clear", "xrizer"])
        #expect(try plugin.descriptorSnapshot() == descriptors)
        #expect(try StackActivation(context: context).localBuildOverrides()?.windows.isEmpty == true)
    }
}
