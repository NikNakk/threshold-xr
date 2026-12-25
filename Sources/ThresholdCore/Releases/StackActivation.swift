import Darwin
import Foundation
import MachO

/// Explicitly switches the per-user service, native selection and Windows plugin.
public struct StackActivation: Sendable {
    public struct Receipt: Codable, Sendable {
        public let stackID: String
        public let buildTag: String
        /// The NotProton composition published with the stack; nil when only the native side was switched.
        public let composition: URL?
        public let activatedAt: Date
    }

    public struct Status: Sendable {
        public let active: Receipt?
        public let canRollBack: Bool
        public let needsRecovery: Bool
        public let xrizerCheckout: URL?
    }

    private struct Snapshot: Codable {
        var files: [Data?]
        var serviceLoaded: Bool
        var serviceRunning: Bool
        var clientLoaded: Bool
        var sessionEnvironment: [String: String?]
        var packages: [String: [String: String]]
    }

    private struct WindowsOverrides: Codable {
        let base: URL
        let descriptors: [Data?]
        let paths: [NotProtonComponentStore.Role: URL]
    }

    private struct Previous: Codable {
        var receipt: Receipt?
        var snapshot: Snapshot
        var windows: WindowsOverrides?
        var xrizer: XrizerOverride?
    }

    private struct Journal: Codable {
        var active: Receipt?
        var previous: Previous?
        var pending: Snapshot?
        var windows: WindowsOverrides?
        var xrizer: XrizerOverride?
        // Retain the original JSON key for recovery across upgrades.
        var pendingXrizer: OverrideFiles?
        /// Package references retained by package_store.py, even if selection changes.
        var retainedPackages: [[String: [String: String]]] = []
    }

    private let context: DiscoveryContext
    private let runner: any CommandRunning
    private let packageManager: LocalPackageManager
    private let plugin: NotProtonPluginInstaller
    private let service: LaunchdService
    private let client: LaunchdService
    private let uid: uid_t

    public init(context: DiscoveryContext, runner: any CommandRunning = ProcessCommandRunner()) {
        let uid = context.userID
        let domain = "gui/\(uid)"
        self.uid = uid
        self.context = context
        self.runner = runner
        packageManager = LocalPackageManager(root: LocalPackageManager.defaultRoot(home: context.homeDirectory))
        plugin = NotProtonPluginInstaller(context: context)
        service = LaunchdService(label: MonadoInstallation.serviceLabel, domain: domain, runner: runner)
        client = LaunchdService(label: MonadoInstallation.clientEnvironmentLabel, domain: domain, runner: runner)
    }

    private var packageRoot: URL { LocalPackageManager.defaultRoot(home: context.homeDirectory) }
    private var support: URL { packageRoot.deletingLastPathComponent() }
    private var journalURL: URL { support.appending(path: "Backups/StackActivation/receipt.json") }
    private var selection: URL { LaunchStack.selectedURL(home: context.homeDirectory) }
    private var servicePlist: URL { context.home("Library/LaunchAgents/\(service.label).plist") }
    private var clientPlist: URL { context.home("Library/LaunchAgents/\(client.label).plist") }
    private var managedFiles: [URL] { [servicePlist, clientPlist, selection] + plugin.descriptorURLs }

    public func status() throws -> Status {
        let journal = try readJournal()
        return Status(active: journal.active, canRollBack: journal.previous != nil || journal.pending != nil || journal.pendingXrizer != nil,
                      needsRecovery: journal.pending != nil || journal.pendingXrizer != nil, xrizerCheckout: journal.xrizer?.checkout)
    }

    public func activate(localStackID: String, composition: URL?) async throws -> Receipt {
        guard ReleaseRepository.isDigest(localStackID) else { throw ReleaseError.invalid("Choose an installed shared build.") }
        let source = packageRoot.appending(path: "stacks/\(localStackID).json")
        return try await activate(composition: composition) {
            let data = try await packageManager.command(["resolve", "--stack", source.path])
            let stack = try JSONDecoder().decode(LaunchStack.self, from: data)
            guard stack.id == localStackID, case let .string(root)? = stack.extra["package_store"],
                  FileProbe.resolved(URL(fileURLWithPath: root)) == FileProbe.resolved(packageRoot) else {
                throw ReleaseError.invalid("The shared build does not belong to this package store.")
            }
            return stack
        }
    }

    /// A release must replace any existing Threshold XR Windows descriptors together.
    public func activate(release: InstalledReleaseStack, composition: URL?) async throws -> Receipt {
        try await activate(composition: composition) {
            // Recheck under the plugin lock in case installation raced preparation.
            if composition == nil, try plugin.descriptorSnapshot().contains(where: { $0 != nil }) {
                throw ReleaseError.invalid("Prepare a matching Windows plugin before switching releases. The active stack has not changed.")
            }
            var stack = try LaunchStack.resolve(release, root: ReleaseInstaller.defaultRoot(home: context.homeDirectory))
            if stack.frameworkRunner == nil {
                stack.keepRuntimeHosts(from: selection)
            } else {
                // A released runner reads profiles only from the user's folder; seed it
                // from the current runner's profiles before the runner changes.
                try ApplicationEditing.ensureUserProfileDirectory(context: context)
            }
            return stack
        }
    }

    public func localBuildOverrides() throws -> LocalBuildOverrides? {
        guard FileProbe.exists(selection) else { return nil }
        let data = try Data(contentsOf: selection)
        let stack = try JSONDecoder().decode(LaunchStack.self, from: data)
        var overrides = LocalBuildOverrides(stack: stack)
        if let state = try readJournal().windows, (try? plugin.descriptorSnapshot()) == state.descriptors {
            overrides.windows = state.paths
        }
        return overrides
    }

    /// Replaces the complete set of overrides in one operation.
    public func applyLocalBuildOverrides(_ paths: [LocalBuildOverrides.Component: URL],
                                         windows: [NotProtonComponentStore.Role: URL]? = nil,
                                         uevr: URL? = nil, log: (@Sendable (String) -> Void)? = nil) async throws {
        try await withActivationLocks {
            let journal = try readJournal()
            try requireNoPendingSwitch(journal)
            guard FileProbe.exists(selection), FileProbe.symlinkDestination(selection) == nil else {
                throw ReleaseError.invalid("Activate a native stack before applying local builds.")
            }
            let current = try JSONDecoder().decode(LaunchStack.self, from: Data(contentsOf: selection))
            let previous = LocalBuildOverrides(stack: current).paths
            var stack = try LocalBuildOverrides.apply(paths, to: current)
            let switchesMonado = previous[.monado] != paths[.monado] ||
                current.monadoBuildTag != stack.monadoBuildTag
            let switchesDriver = previous[.kosmickrisp] != paths[.kosmickrisp]
            if switchesMonado, previous[.monado] == nil {
                // Make sure the stack can reinstall its service when the override is removed.
                _ = try serviceFiles(for: current)
            }
            var prepared: NotProtonPluginInstaller.PreparedPlugin?
            var completed = journal
            if let windows {
                log?("Checking installed NotProton components…\n")
                let descriptors = try plugin.descriptorSnapshot()
                let active = try plugin.activeComposition(descriptors: descriptors)
                let prior = journal.windows.flatMap { $0.descriptors == descriptors ? $0 : nil }
                let base = prior?.base ?? active
                if prior != nil {
                    guard try ReleaseInstaller.fileDigest(base.appending(path: "threshold-notproton.json")) == base.lastPathComponent else {
                        throw ReleaseError.invalid("The saved plugin manifest changed.")
                    }
                    _ = try plugin.prepare(from: base, checkRuntimeDescriptor: true)
                }
                let composition: URL
                if windows.isEmpty {
                    guard prior != nil else {
                        throw ReleaseError.invalid("The active plugin has changed. Reopen Local Build Overrides.")
                    }
                    composition = base
                    completed.windows = nil
                } else {
                    composition = try await LocalBuildFolder.compose(base: base, paths: windows, tag: stack.monadoBuildTag,
                                                                     context: context, uevr: uevr, log: log)
                }
                log?("Verifying plugin and Monado clients…\n")
                let next = try preparePlugin(composition, tag: stack.monadoBuildTag)
                prepared = next
                if !windows.isEmpty {
                    completed.windows = WindowsOverrides(base: base, descriptors: next.descriptors.map(Optional.some), paths: windows)
                }
                if !switchesMonado && !switchesDriver {
                    log?("Applying native and Windows choices…\n")
                    try publishOverrides(stack: stack, prepared: next, descriptors: descriptors,
                                         journal: journal, completed: completed)
                    return
                }
            }
            guard switchesMonado || switchesDriver else {
                try stack.write(to: selection)
                return
            }

            // Record both driver variables so reverting restores an explicit driver setting as well.
            let driverKey = LocalBuildOverrides.driverKey
            let driverNames = ["VK_DRIVER_FILES", "VK_ICD_FILENAMES"]
            let agent = try LaunchAgentDefinition.load(from: servicePlist)
            let savedDriver: [String: StackJSON]
            if case let .object(saved)? = current.extra[driverKey] {
                savedDriver = saved
            } else {
                savedDriver = Dictionary(uniqueKeysWithValues: driverNames.map { name in
                    (name, agent.environment[name].map(StackJSON.string) ?? .null)
                })
            }
            var driver: [String: StackJSON]?
            if let icd = paths[.kosmickrisp] {
                driver = ["VK_DRIVER_FILES": .string(icd.standardizedFileURL.path), "VK_ICD_FILENAMES": .null]
                stack.extra[driverKey] = .object(savedDriver)
            } else if previous[.kosmickrisp] != nil {
                driver = savedDriver
                stack.extra[driverKey] = nil
            }
            log?("Applying service and component changes…\n")
            _ = try await activateLocked(stack, composition: nil, journal: journal, developerOverride: true,
                                         reinstallService: switchesMonado, driverOverride: driver, overridePlugin: prepared, overrideState: completed.windows)
        }
    }

    private func withActivationLocks<T>(operation: () async throws -> T) async throws -> T {
        let lock = try LocalPackageManager.acquireMutationLock(root: packageRoot)
        defer { LocalPackageManager.releaseMutationLock(lock) }
        let pluginLock = try plugin.acquireLock()
        defer { plugin.releaseLock(pluginLock) }
        return try await operation()
    }

    private func requireNoPendingSwitch(_ journal: Journal) throws {
        guard journal.pending == nil, journal.pendingXrizer == nil else {
            throw ReleaseError.invalid("Recover the interrupted stack switch before activating another stack.")
        }
    }

    private func activate(composition: URL?, load: () async throws -> LaunchStack) async throws -> Receipt {
        try await withActivationLocks {
            let journal = try readJournal()
            try requireNoPendingSwitch(journal)
            var stack = try await load()
            try stack.keepPreparedRoute(from: selection)
            return try await activateLocked(stack, composition: composition, journal: journal)
        }
    }

    private func publishOverrides(stack: LaunchStack, prepared: NotProtonPluginInstaller.PreparedPlugin,
                                  descriptors: [Data?], journal: Journal, completed: Journal) throws {
        let before = OverrideFiles(selection: try Data(contentsOf: selection), descriptors: descriptors)
        var pending = journal
        pending.pendingXrizer = before
        try writeJournal(pending)
        do {
            try plugin.publish(prepared, originals: descriptors)
            try stack.write(to: selection)
            try writeJournal(completed)
        } catch {
            try restoreOverrideFiles(before)
            try writeJournal(journal)
            throw error
        }
    }

    private func preparePlugin(_ composition: URL, tag: String) throws -> NotProtonPluginInstaller.PreparedPlugin {
        try plugin.prepare(from: composition, checkRuntimeDescriptor: true) { library, arm64 in
            try MonadoInstallation.requireBuildTag(tag, binary: library, cpu: arm64 ? CPU_TYPE_ARM64 : CPU_TYPE_X86_64,
                                                   role: arm64 ? "NotProton arm64 Monado client" : "NotProton x86_64 Monado client")
        }
    }

    private func activateLocked(_ stack: LaunchStack, composition: URL?, journal: Journal,
                                developerOverride: Bool = false, reinstallService: Bool = true,
                                driverOverride: [String: StackJSON]? = nil,
                                overridePlugin: NotProtonPluginInstaller.PreparedPlugin? = nil,
                                overrideState: WindowsOverrides? = nil) async throws -> Receipt {
        let serviceFiles = try reinstallService ? self.serviceFiles(for: stack) : nil
        let runtime = stack.native.runtimeJSON
        guard runtime.hasPrefix("/"), !runtime.contains(where: \.isNewline),
              let library = OpenXRRuntimeManifest.load(URL(fileURLWithPath: runtime))?.libraryURL else {
            throw ReleaseError.invalid("The stack’s native OpenXR runtime manifest is missing or invalid.")
        }
        if let (executable, _) = serviceFiles {
            try MonadoInstallation.requireBuildTag(stack.monadoBuildTag, binary: executable, cpu: CPU_TYPE_ARM64, role: "Monado service")
        }
        try MonadoInstallation.requireBuildTag(stack.monadoBuildTag, binary: library, cpu: CPU_TYPE_ARM64, role: "Native Monado client")
        let clientAgent = try reinstallService ? clientDefinition(runtime: runtime) : nil
        let descriptors = try plugin.descriptorSnapshot()
        let prepared = try overridePlugin ?? composition.map { try preparePlugin($0, tag: stack.monadoBuildTag) }
        let previousEnvironment = FileProbe.exists(servicePlist) ? try LaunchAgentDefinition.load(from: servicePlist).environment : [:]
        let before = try await capture(descriptors: descriptors)
        var transaction = journal
        transaction.pending = before
        let packages = Self.packages(for: try JSONEncoder().encode(stack))
        transaction.retainedPackages += [before.packages, packages]
        try writeJournal(transaction)
        do {
            if let (executable, helper) = serviceFiles {
                try await run(helper.path, ["install"], action: "Installing the Monado service", timeout: 45)
                let installed = try LaunchAgentDefinition.load(from: servicePlist)
                let job = try await service.status()
                guard installed.program == executable.path, job.isLoaded, job.program == executable.path else {
                    throw ReleaseError.invalid("launchd did not register the selected Monado executable.")
                }
                guard previousEnvironment.allSatisfy({ $0.key == "XRT_NO_STDIN" || installed.environment[$0.key] == $0.value }) else {
                    throw ReleaseError.invalid("The Monado installer changed saved service settings.")
                }
            }
            var installed = try LaunchAgentDefinition.load(from: servicePlist)
            var driverEnvironment = installed.environment
            if let driverOverride {
                for (name, value) in driverOverride {
                    if case let .string(path) = value { driverEnvironment[name] = path }
                    else { driverEnvironment[name] = nil }
                }
            } else if !developerOverride {
                driverEnvironment = try monadoDriverEnvironment(installed.environment, for: stack, previousSelection: before.files[2])
            }
            if driverEnvironment != installed.environment {
                installed.environment = driverEnvironment
                try installed.serialized().write(to: servicePlist, options: .atomic)
                if reinstallService || before.serviceLoaded { try await service.reload(plist: servicePlist) }
            }
            if let clientAgent {
                try clientAgent.serialized().write(to: clientPlist, options: .atomic)
                try await client.reload(plist: clientPlist)
                try await waitForClientAgent(clientAgent)
                var environment = before.sessionEnvironment
                environment.updateValue(runtime, forKey: "XR_RUNTIME_JSON")
                try await setSessionEnvironment(environment)
            }
            if let prepared { try plugin.publish(prepared, originals: descriptors) }
            try stack.write(to: selection)
            if before.serviceRunning { try await service.start() }
            let receipt = Receipt(stackID: stack.id, buildTag: stack.monadoBuildTag,
                                  composition: prepared?.directory, activatedAt: Date())
            if developerOverride {
                var completed = journal
                completed.windows = overrideState
                completed.retainedPackages = [packages] + (journal.previous.map { [$0.snapshot.packages] } ?? [])
                try writeJournal(completed)
            } else {
                try writeJournal(Journal(active: receipt, previous: Previous(receipt: journal.active, snapshot: before, windows: journal.windows, xrizer: journal.xrizer),
                                         retainedPackages: [packages, before.packages]))
            }
            return receipt
        } catch {
            try await recoverAfterFailure(before, journal: journal, cause: error)
        }
    }

    /// Recovers an interrupted change, or restores the state before the last activation.
    @discardableResult
    public func rollback() async throws -> Receipt? {
        let lock = try LocalPackageManager.acquireMutationLock(root: packageRoot)
        defer { LocalPackageManager.releaseMutationLock(lock) }
        let pluginLock = try plugin.acquireLock()
        defer { plugin.releaseLock(pluginLock) }
        var journal = try readJournal()
        let descriptors = try plugin.descriptorSnapshot()
        if let interrupted = journal.pendingXrizer {
            try restoreOverrideFiles(interrupted)
            journal.pendingXrizer = nil
            try writeJournal(journal)
            return journal.active
        }
        if let interrupted = journal.pending {
            try await restore(interrupted)
            journal.pending = nil
            // A recovered switch no longer needs to pin the abandoned candidate.
            journal.retainedPackages = [interrupted.packages] + (journal.previous.map { [$0.snapshot.packages] } ?? [])
            try writeJournal(journal)
            return journal.active
        }
        guard let previous = journal.previous else { throw ReleaseError.invalid("There is no stack switch to roll back.") }
        let before = try await capture(descriptors: descriptors)
        var transaction = journal
        transaction.pending = before
        // A developer may have selected different packages since the last activation.
        transaction.retainedPackages.append(before.packages)
        try writeJournal(transaction)
        do {
            try await restore(previous.snapshot)
            try writeJournal(Journal(active: previous.receipt, windows: previous.windows, xrizer: previous.xrizer, retainedPackages: [previous.snapshot.packages]))
            return previous.receipt
        } catch {
            try await recoverAfterFailure(before, journal: journal, cause: error)
        }
    }

    private func recoverAfterFailure(_ snapshot: Snapshot, journal: Journal, cause: Error) async throws -> Never {
        do {
            try await restore(snapshot)
            try writeJournal(journal)
        } catch {
            throw ReleaseError.invalid("Stack switch failed. \(cause.localizedDescription) Recovery also failed. \(error.localizedDescription) The recovery receipt is saved at \(journalURL.path).")
        }
        throw ReleaseError.invalid("Stack switch failed and the previous configuration was restored. \(cause.localizedDescription)")
    }

    private func capture(descriptors: [Data?]) async throws -> Snapshot {
        let serviceJob = try await service.status()
        let clientJob = try await client.status()
        let broker = LaunchdService(label: MonadoInstallation.machServiceName, domain: service.domain, runner: runner)
        let brokerJob = try await broker.status()
        let tempPlists = [service.label, broker.label].map { URL(fileURLWithPath: "/tmp/\($0).\(uid).plist") }
        // The installer removes temporary registrations. They belong to a developer session.
        guard !brokerJob.isLoaded, !tempPlists.contains(where: FileProbe.exists),
              !serviceJob.isLoaded || serviceJob.plistPath == servicePlist.path,
              !clientJob.isLoaded || clientJob.plistPath == clientPlist.path else {
            throw ReleaseError.invalid("Unload the temporary Monado registration before switching stacks.")
        }
        let files = try [servicePlist, clientPlist, selection].map { path -> Data? in
            guard FileProbe.symlinkDestination(path) == nil else {
                throw ReleaseError.invalid("Stack activation cannot replace the symbolic link at \(path.path).")
            }
            return FileProbe.exists(path) ? try Data(contentsOf: path) : nil
        }
        guard !serviceJob.isLoaded || files[0] != nil, !clientJob.isLoaded || files[1] != nil else {
            throw ReleaseError.invalid("A loaded LaunchAgent is missing its property list.")
        }
        var names = Set(MonadoInstallation.discover(context: context).clientSessionVariables.keys)
        names.insert("XR_RUNTIME_JSON")
        var environment: [String: String?] = [:]
        for name in names.sorted() {
            let session = try await runner.run("/bin/launchctl", "getenv", name)
            guard session.succeeded else {
                throw ReleaseError.invalid("Could not read \(name) from launchd. \(session.combinedOutput)")
            }
            var value = session.standardOutput
            if value.hasSuffix("\n") { value.removeLast() }
            environment.updateValue(value.isEmpty ? nil : value, forKey: name)
        }
        return Snapshot(files: files + descriptors, serviceLoaded: serviceJob.isLoaded,
                        serviceRunning: serviceJob.isRunning, clientLoaded: clientJob.isLoaded,
                        sessionEnvironment: environment, packages: Self.packages(for: files[2]))
    }

    private func restore(_ snapshot: Snapshot) async throws {
        guard snapshot.files.count == managedFiles.count else { throw ReleaseError.invalid("The stack recovery receipt is incomplete.") }
        // Restore independent parts even if one operation fails. Leave the pending
        // receipt in place so a partial recovery can be retried.
        var failures: [String] = []
        do { try await service.unload() } catch { failures.append(error.localizedDescription) }
        do { try await client.unload() } catch { failures.append(error.localizedDescription) }
        for (path, contents) in zip(managedFiles, snapshot.files) {
            do {
                if let contents { try contents.write(to: path, options: .atomic) }
                else if FileProbe.exists(path) { try FileManager.default.removeItem(at: path) }
            } catch { failures.append("\(path.path) — \(error.localizedDescription)") }
        }
        if snapshot.clientLoaded {
            do {
                try await client.load(plist: clientPlist)
                try await waitForClientAgent(LaunchAgentDefinition.load(from: clientPlist))
            } catch { failures.append(error.localizedDescription) }
        }
        do { try await setSessionEnvironment(snapshot.sessionEnvironment) } catch { failures.append(error.localizedDescription) }
        if snapshot.serviceLoaded {
            do {
                try await service.load(plist: servicePlist)
                if snapshot.serviceRunning { try await service.start() }
            } catch { failures.append(error.localizedDescription) }
        }
        guard failures.isEmpty else { throw ReleaseError.invalid(failures.joined(separator: "\n")) }
    }

    private func waitForClientAgent(_ definition: LaunchAgentDefinition) async throws {
        guard definition.runAtLoad else { return }
        for _ in 0..<20 {
            let job = try await client.status()
            if job.state == .loadedIdle, (job.runs ?? 0) > 0 {
                guard !job.lastExitWasAbnormal else {
                    throw ReleaseError.invalid("The client-environment LaunchAgent exited with an error.")
                }
                return
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw ReleaseError.invalid("The client-environment LaunchAgent did not finish updating the session.")
    }

    private func monadoDriverEnvironment(_ environment: [String: String], for stack: LaunchStack,
                                         previousSelection: Data?) throws -> [String: String] {
        // The VR service's driver: KosmicKrisp, or the MoltenVK beside Monado where macOS is too old for it.
        func driver(_ stack: LaunchStack) -> String? {
            context.runsKosmicKrisp ? stack.native.components["kk_icd"] : MacGraphics.moltenVK(besideRuntime: stack.native.runtimeJSON).path
        }
        guard let stackICD = driver(stack) else { return environment }
        let previous = previousSelection.flatMap { try? JSONDecoder().decode(LaunchStack.self, from: $0) }
        // Both, because macOS may have been updated since.
        let previousPaths = previous.map { stack in
            [stack.native.components["kk_icd"], MacGraphics.moltenVK(besideRuntime: stack.native.runtimeJSON).path]
                .compactMap { $0.map { FileProbe.resolved(URL(fileURLWithPath: $0)).path } }
        } ?? []
        let managedRoots = ["kosmickrisp", "monado"].flatMap { component in
            [packageRoot.appending(path: "packages/\(component)"),
             ReleaseInstaller.defaultRoot(home: context.homeDirectory).appending(path: component)]
        }.map { FileProbe.resolved($0).path + "/" }
        let configured = environment["VK_DRIVER_FILES"] ?? environment["VK_ICD_FILENAMES"]
        let paths = configured?.split(separator: ":", omittingEmptySubsequences: false).map(String.init) ?? []
        // Keep explicit, usable drivers outside the managed store, such as Homebrew MoltenVK.
        // Drivers managed by a stack follow its pins rather than an earlier installation.
        let followsExplicitOverride = !paths.isEmpty && paths.allSatisfy { path in
            guard Self.usableVulkanICD(path) else { return false }
            let resolved = FileProbe.resolved(URL(fileURLWithPath: path)).path
            return !previousPaths.contains(resolved) && !managedRoots.contains { resolved.hasPrefix($0) }
        }
        var updated = environment
        if followsExplicitOverride {
            updated["VK_DRIVER_FILES"] = configured
        } else {
            guard Self.usableVulkanICD(stackICD) else {
                guard context.runsKosmicKrisp else {
                    throw ReleaseError.invalid("These VR components need macOS 26 or later. Update macOS, or choose a newer set if there is one.")
                }
                throw ReleaseError.invalid("The stack’s Vulkan driver manifest or library is unavailable: \(stackICD).")
            }
            updated["VK_DRIVER_FILES"] = stackICD
        }
        updated.removeValue(forKey: "VK_ICD_FILENAMES")
        return updated
    }

    static func usableVulkanICD(_ path: String) -> Bool {
        guard path.hasPrefix("/") else { return false }
        let manifest = FileProbe.resolved(URL(fileURLWithPath: path))
        guard let bytes = try? Data(contentsOf: manifest),
              let json = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any],
              let icd = json["ICD"] as? [String: Any],
              let library = icd["library_path"] as? String, !library.isEmpty else { return false }
        let libraryURL = library.hasPrefix("/") ? URL(fileURLWithPath: library)
            : manifest.deletingLastPathComponent().appending(path: library)
        return FileManager.default.isReadableFile(atPath: libraryURL.standardizedFileURL.path)
    }

    private func clientDefinition(runtime: String) throws -> LaunchAgentDefinition {
        let quoted = "'" + runtime.replacingOccurrences(of: "'", with: "'\\''") + "'"
        let command = "/bin/launchctl setenv XR_RUNTIME_JSON \(quoted)"
        if !FileProbe.exists(clientPlist) {
            return LaunchAgentDefinition(url: clientPlist, raw: [
                "Label": .string(client.label), "RunAtLoad": .bool(true), "KeepAlive": .bool(false),
                "ProgramArguments": .array([.string("/bin/sh"), .string("-c"), .string(command)]),
            ])
        }
        var definition = try LaunchAgentDefinition.load(from: clientPlist)
        let args = definition.programArguments
        guard definition.label == client.label, definition.program == "/bin/sh",
              args.count == 3, args[0] == "/bin/sh", args[1] == "-c",
              let range = MonadoInstallation.runtimeAssignment(in: args[2]) else {
            throw ReleaseError.invalid("The client-environment LaunchAgent does not have a recognizable XR_RUNTIME_JSON assignment.")
        }
        definition.raw["ProgramArguments"] = .array([.string(args[0]), .string(args[1]),
            .string(args[2].replacingCharacters(in: range, with: quoted))])
        return definition
    }

    private func serviceFiles(for stack: LaunchStack) throws -> (URL, URL) {
        let file: URL
        if case let .object(snapshot)? = stack.extra["monado_service_snapshot"],
           case let .string(path)? = snapshot["path"], path.hasPrefix("/"),
           case let .string(digest)? = snapshot["sha256"] {
            file = FileProbe.resolved(URL(fileURLWithPath: path))
            guard try ReleaseInstaller.fileDigest(file) == digest else {
                throw ReleaseError.invalid("The packaged Monado service differs from its saved hash.")
            }
        } else if let path = stack.artifacts["monado/macos-arm64"], path.hasPrefix("/") {
            file = FileProbe.resolved(URL(fileURLWithPath: path).appending(path: "bin/monado-service"))
        } else {
            throw ReleaseError.invalid("Choose a stack with a packaged Monado service.")
        }
        let tool = file.deletingLastPathComponent().appending(path: "monado-service-xpc-control")
        guard file.lastPathComponent == "monado-service", FileProbe.isExecutableFile(file),
              FileProbe.isExecutableFile(tool), FileProbe.resolved(tool).path == tool.path else {
            throw ReleaseError.invalid("The Monado package needs monado-service and its sibling monado-service-xpc-control.")
        }
        return (file, tool)
    }

    private func setSessionEnvironment(_ environment: [String: String?]) async throws {
        var failures: [String] = []
        for (name, value) in environment.sorted(by: { $0.key < $1.key }) {
            let args = value.map { ["setenv", name, $0] } ?? ["unsetenv", name]
            do { try await run("/bin/launchctl", args, action: "Setting the session variable \(name)") }
            catch { failures.append(error.localizedDescription) }
        }
        guard failures.isEmpty else { throw ReleaseError.invalid(failures.joined(separator: "\n")) }
    }

    private func run(_ path: String, _ arguments: [String], action: String, timeout: TimeInterval = 10) async throws {
        let result = try await runner.run(path, arguments: arguments, timeout: timeout)
        guard result.succeeded else {
            throw ReleaseError.invalid("\(action) failed (exit status \(result.exitCode)). \(result.combinedOutput)")
        }
    }

    private func readJournal() throws -> Journal {
        guard FileProbe.exists(journalURL) else { return Journal() }
        return try JSONDecoder().decode(Journal.self, from: Data(contentsOf: journalURL))
    }

    private func writeJournal(_ journal: Journal) throws {
        try FileManager.default.createDirectory(at: journalURL.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(journal).write(to: journalURL, options: .atomic)
    }

    private static func packages(for selection: Data?) -> [String: [String: String]] {
        guard let selection, let stack = try? JSONDecoder().decode(LaunchStack.self, from: selection),
              case let .object(refs)? = stack.extra["packages"] else { return [:] }
        return refs.compactMapValues { value in
            guard case let .object(ref) = value, case let .string(id)? = ref["id"] else { return nil }
            return ["id": id]
        }
    }
}

extension StackActivation {
    // Older versions stored a separate restore point for the xrizer builder.
    private struct XrizerOverride: Codable {
        var checkout: URL
        var stackID: String
        var previousNative: URL?
        var installedNative: URL?
        var previousDescriptors: [Data?]?
        var installedDescriptors: [Data?]?
    }

    struct OverrideFiles: Codable, Sendable {
        var selection: Data?
        var descriptors: [Data?]?
    }

    public func restoreXrizer() async throws {
        try await withActivationLocks {
            let journal = try readJournal()
            try requireNoPendingSwitch(journal)
            guard let state = journal.xrizer else {
                throw ReleaseError.invalid("There is no xrizer build to restore.")
            }
            guard FileProbe.symlinkDestination(selection) == nil else {
                throw ReleaseError.invalid("Cannot replace a symbolic link to the selected stack.")
            }
            let data = try Data(contentsOf: selection)
            let stack = try JSONDecoder().decode(LaunchStack.self, from: data)
            var paths = LocalBuildOverrides(stack: stack).paths
            var updated: LaunchStack?
            if state.stackID == stack.id, let installed = state.installedNative,
               paths[.xrizer]?.path == installed.path {
                paths[.xrizer] = state.previousNative
                updated = try LocalBuildOverrides.apply(paths, to: stack)
            }
            // Leave any later, independently selected plugin in place.
            let descriptors = try state.installedDescriptors == nil ? nil : plugin.descriptorSnapshot()
            let restorePlugin = descriptors != nil && descriptors == state.installedDescriptors
            let before = OverrideFiles(selection: updated == nil ? nil : data, descriptors: restorePlugin ? descriptors : nil)
            var pending = journal
            pending.pendingXrizer = before
            try writeJournal(pending)
            do {
                if restorePlugin { try restoreOverrideFiles(.init(descriptors: state.previousDescriptors)) }
                try updated?.write(to: selection)
                var completed = journal
                completed.xrizer = nil
                try writeJournal(completed)
            } catch {
                try restoreOverrideFiles(before)
                try writeJournal(journal)
                throw error
            }
        }
    }

    private func restoreOverrideFiles(_ files: OverrideFiles) throws {
        if let descriptors = files.descriptors {
            guard descriptors.count == plugin.descriptorURLs.count else {
                throw ReleaseError.invalid("The local override recovery receipt is incomplete.")
            }
            for (url, data) in zip(plugin.descriptorURLs, descriptors) {
                if let data { try data.write(to: url, options: .atomic) }
                else if FileProbe.exists(url) { try FileManager.default.removeItem(at: url) }
            }
        }
        try files.selection?.write(to: selection, options: .atomic)
    }
}
