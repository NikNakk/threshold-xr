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

        _ = try await fixture.activation.activate(release: release, composition: nil)
        let profiles = fixture.home.url.appending(path: "Library/Application Support/Threshold XR/Profiles")
        #expect(FileManager.default.fileExists(atPath: profiles.appending(path: "demo.json").path))
        let selected = try JSONDecoder().decode(LaunchStack.self, from: Data(contentsOf: fixture.selection))
        #expect(selected.frameworkRunner == root.appending(path: "threshold-runtime/test/macos-arm64/bin/threshold-run").path)
        #expect(ApplicationEditing.profileDirectory(context: fixture.home.context()).path == profiles.path)
    }

    @Test func curatedSetupActivatesAnInstalledStackWithoutDownloading() async throws {
        let fixture = try Fixture()
        try fixture.recordInstalledStack(fixture.release.stack)
        let outcome = try await fixture.curated().installAndActivate(
            PublishedStack(stack: fixture.release.stack, channel: .stable, publishedAt: nil))
        #expect(!outcome.downloaded)
        #expect(!outcome.windowsPluginNeedsRebuild)
        #expect(outcome.receipt.buildTag == fixture.tag)
        #expect(try fixture.activation.status().canRollBack)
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
            runner = Runner(serviceAgent: serviceAgent, clientAgent: clientAgent, executable: executable)
            activation = StackActivation(context: home.context(), runner: runner)
        }

        private static func binary(tag: String, cpu: cpu_type_t, type: Int32) -> Data {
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
            #expect(await runner.runtime == "/prior/session-override.json")
            #expect(await runner.serviceLoaded)
            #expect(await runner.clientLoaded)
        }
    }

    private actor Runner: CommandRunning {
        let serviceAgent: URL
        let clientAgent: URL
        let executable: URL
        var runtime = "/prior/session-override.json"
        var installCalls = 0
        var serviceLoaded = true
        var clientLoaded = true
        private var setenvFailures = 0

        init(serviceAgent: URL, clientAgent: URL, executable: URL) {
            self.serviceAgent = serviceAgent
            self.clientAgent = clientAgent
            self.executable = executable
        }

        func failSettingRuntime(times: Int = 1) { setenvFailures = times }

        func run(_ command: String, arguments: [String], timeout: TimeInterval) async throws -> CommandResult {
            if arguments == ["install"] {
                installCalls += 1
                var plist = try LaunchAgentDefinition.load(from: serviceAgent)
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
                        state = not running
                        runs = 1
                        last exit code = 0
                    }
                    """)
            case "getenv":
                return .init(exitCode: 0, standardOutput: arguments[1] == "XR_RUNTIME_JSON" ? runtime + "\n" : "0\n")
            case "setenv":
                guard arguments[1] == "XR_RUNTIME_JSON" else { return .init(exitCode: 0) }
                if setenvFailures > 0 {
                    setenvFailures -= 1
                    return .init(exitCode: 1, standardError: "Injected failure")
                }
                runtime = arguments[2]
            case "bootout":
                if service { serviceLoaded = false }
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
