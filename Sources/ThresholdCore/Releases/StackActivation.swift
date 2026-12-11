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
    }

    private struct Snapshot: Codable {
        var files: [Data?]
        var serviceLoaded: Bool
        var serviceRunning: Bool
        var clientLoaded: Bool
        var sessionEnvironment: [String: String?]
        var packages: [String: [String: String]]
    }

    private struct Previous: Codable {
        var receipt: Receipt?
        var snapshot: Snapshot
    }

    private struct Journal: Codable {
        var active: Receipt?
        var previous: Previous?
        var pending: Snapshot?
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
        return Status(active: journal.active, canRollBack: journal.previous != nil || journal.pending != nil,
                      needsRecovery: journal.pending != nil)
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

    /// With no composition, the Windows plugin is left as it is: only Monado, the client
    /// environment and the native selection change.
    public func activate(release: InstalledReleaseStack, composition: URL?) async throws -> Receipt {
        try await activate(composition: composition) {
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

    private func activate(composition: URL?, load: () async throws -> LaunchStack) async throws -> Receipt {
        let lock = try LocalPackageManager.acquireMutationLock(root: packageRoot)
        defer { LocalPackageManager.releaseMutationLock(lock) }
        let pluginLock = try plugin.acquireLock()
        defer { plugin.releaseLock(pluginLock) }
        let journal = try readJournal()
        guard journal.pending == nil else {
            throw ReleaseError.invalid("Recover the interrupted stack switch before activating another stack.")
        }
        let stack = try await load()
        let (executable, helper) = try serviceFiles(for: stack)
        let runtime = stack.native.runtimeJSON
        guard runtime.hasPrefix("/"), !runtime.contains(where: \.isNewline),
              let library = OpenXRRuntimeManifest.load(URL(fileURLWithPath: runtime))?.libraryURL else {
            throw ReleaseError.invalid("The stack’s native OpenXR runtime manifest is missing or invalid.")
        }
        try MonadoInstallation.requireBuildTag(stack.monadoBuildTag, binary: executable, cpu: CPU_TYPE_ARM64, role: "Monado service")
        try MonadoInstallation.requireBuildTag(stack.monadoBuildTag, binary: library, cpu: CPU_TYPE_ARM64, role: "Native Monado client")
        let clientAgent = try clientDefinition(runtime: runtime)
        let descriptors = try plugin.descriptorSnapshot()
        let prepared = try composition.map { composition in
            try plugin.prepare(from: composition, checkRuntimeDescriptor: true) { library, arm64 in
                try MonadoInstallation.requireBuildTag(stack.monadoBuildTag, binary: library, cpu: arm64 ? CPU_TYPE_ARM64 : CPU_TYPE_X86_64,
                                                       role: arm64 ? "NotProton arm64 Monado client" : "NotProton x86_64 Monado client")
            }
        }
        let previousEnvironment = FileProbe.exists(servicePlist) ? try LaunchAgentDefinition.load(from: servicePlist).environment : [:]
        let before = try await capture(descriptors: descriptors)
        var transaction = journal
        transaction.pending = before
        let packages = Self.packages(for: try JSONEncoder().encode(stack))
        transaction.retainedPackages += [before.packages, packages]
        try writeJournal(transaction)
        do {
            try await run(helper.path, ["install"], action: "Installing the Monado service", timeout: 45)
            var installed = try LaunchAgentDefinition.load(from: servicePlist)
            let job = try await service.status()
            guard installed.program == executable.path, job.isLoaded, job.program == executable.path else {
                throw ReleaseError.invalid("launchd did not register the selected Monado executable.")
            }
            guard previousEnvironment.allSatisfy({ $0.key == "XRT_NO_STDIN" || installed.environment[$0.key] == $0.value }) else {
                throw ReleaseError.invalid("The Monado installer changed saved service settings.")
            }
            let driverEnvironment = try monadoDriverEnvironment(installed.environment, for: stack, previousSelection: before.files[2])
            if driverEnvironment != installed.environment {
                installed.environment = driverEnvironment
                try installed.serialized().write(to: servicePlist, options: .atomic)
                try await service.reload(plist: servicePlist)
            }
            try clientAgent.serialized().write(to: clientPlist, options: .atomic)
            try await client.reload(plist: clientPlist)
            try await waitForClientAgent(clientAgent)
            var environment = before.sessionEnvironment
            environment.updateValue(runtime, forKey: "XR_RUNTIME_JSON")
            try await setSessionEnvironment(environment)
            if let prepared { try plugin.publish(prepared, originals: descriptors) }
            try stack.write(to: selection)
            if before.serviceRunning { try await service.start() }
            let receipt = Receipt(stackID: stack.id, buildTag: stack.monadoBuildTag,
                                  composition: prepared?.directory, activatedAt: Date())
            try writeJournal(Journal(active: receipt, previous: Previous(receipt: journal.active, snapshot: before),
                                     retainedPackages: [packages, before.packages]))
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
        if let interrupted = journal.pending {
            try await restore(interrupted)
            journal.pending = nil
            try writeJournal(journal)
            return journal.active
        }
        guard let previous = journal.previous else { throw ReleaseError.invalid("There is no stack switch to roll back.") }
        let before = try await capture(descriptors: descriptors)
        var transaction = journal
        transaction.pending = before
        try writeJournal(transaction)
        do {
            try await restore(previous.snapshot)
            try writeJournal(Journal(active: previous.receipt, retainedPackages: [previous.snapshot.packages]))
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
        guard let stackICD = stack.native.components["kk_icd"] else { return environment }
        let previous = previousSelection.flatMap { try? JSONDecoder().decode(LaunchStack.self, from: $0) }
        let previousPath = previous?.native.components["kk_icd"].map {
            FileProbe.resolved(URL(fileURLWithPath: $0)).path
        }
        let managedRoots = [
            packageRoot.appending(path: "packages/kosmickrisp"),
            ReleaseInstaller.defaultRoot(home: context.homeDirectory).appending(path: "kosmickrisp"),
        ].map { FileProbe.resolved($0).path + "/" }
        let configured = environment["VK_DRIVER_FILES"] ?? environment["VK_ICD_FILENAMES"]
        let paths = configured?.split(separator: ":", omittingEmptySubsequences: false).map(String.init) ?? []
        // Keep explicit, usable drivers outside the managed store, such as Homebrew MoltenVK.
        // Drivers managed by a stack follow its pins rather than an earlier installation.
        let followsExplicitOverride = !paths.isEmpty && paths.allSatisfy { path in
            guard Self.usableVulkanICD(path) else { return false }
            let resolved = FileProbe.resolved(URL(fileURLWithPath: path)).path
            return resolved != previousPath && !managedRoots.contains { resolved.hasPrefix($0) }
        }
        var updated = environment
        if followsExplicitOverride {
            updated["VK_DRIVER_FILES"] = configured
        } else {
            guard Self.usableVulkanICD(stackICD) else {
                throw ReleaseError.invalid("The stack’s Vulkan driver manifest or library is unavailable: \(stackICD).")
            }
            updated["VK_DRIVER_FILES"] = stackICD
        }
        updated.removeValue(forKey: "VK_ICD_FILENAMES")
        return updated
    }

    private static func usableVulkanICD(_ path: String) -> Bool {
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
