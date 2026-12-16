import Darwin
import Foundation

/// The UI and developer CLI use the same bundled package backend. No package
/// installation, retention or selection policy is reimplemented in Swift.
public actor LocalPackageManager {
    public struct Stack: Decodable, Sendable, Identifiable {
        public var id: String
        public var label: String?
        public var created: String
        public var available: Bool
    }
    public struct Override: Decodable, Sendable {
        public var reason: String
        public var reference: [String: String]
    }
    public struct State: Decodable, Sendable {
        public var pins: [String: String]
        public var appOverrides: [String: [String: Override]]
        enum CodingKeys: String, CodingKey { case pins; case appOverrides = "app_overrides" }
    }
    public struct Listing: Decodable, Sendable {
        public var state: State
        public var stacks: [Stack]
        public var selected: String?
        public var recipePackages: [String]
        public var hasPreparedRoute: Bool?
        enum CodingKeys: String, CodingKey {
            case state, stacks, selected
            case recipePackages = "recipe_packages"
            case hasPreparedRoute = "has_prepared_route"
        }
    }
    public struct PrunePlan: Decodable, Sendable {
        public struct Package: Decodable, Sendable {
            public var name: String
            public var id: String
            public var logicalBytes: Int64
            enum CodingKeys: String, CodingKey { case name, id; case logicalBytes = "logical_bytes" }
        }
        public var packages: [Package]
        public var logicalBytes: Int64 { packages.reduce(0) { $0 + $1.logicalBytes } }
    }

    public static var bundledHelper: URL {
        Bundle.module.url(forResource: "threshold_packages", withExtension: "py", subdirectory: "PackageManager")!
    }
    public static func defaultRoot(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        home.appending(path: "Library/Application Support/Threshold XR/LocalPackages")
    }
    static func acquireMutationLock(root: URL) throws -> Int32 {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let lock = open(root.appending(path: ".mutation.lock").path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard lock >= 0 else { throw ReleaseError.invalid("Could not open the shared package lock.") }
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else {
            close(lock)
            throw ReleaseError.invalid("Another operation is updating the shared packages.")
        }
        return lock
    }

    static func releaseMutationLock(_ lock: Int32) {
        flock(lock, LOCK_UN)
        close(lock)
    }

    public let root: URL
    public let helper: URL
    public let selection: URL
    public init(root: URL = LocalPackageManager.defaultRoot(), helper: URL = LocalPackageManager.bundledHelper, selection: URL? = nil) {
        self.root = root; self.helper = helper
        self.selection = selection ?? root.deletingLastPathComponent().appending(path: "selected-launch-stack.json")
    }

    /// Off the main actor. File-backed output avoids pipe-buffer deadlocks for
    /// manifests containing long build provenance and diagnostics.
    public func command(_ arguments: [String]) async throws -> Data {
        let helper = helper, root = root, selection = selection
        return try await Task.detached {
            let temporary = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: temporary) }
            let out = temporary.appending(path: "out"), err = temporary.appending(path: "err")
            FileManager.default.createFile(atPath: out.path, contents: nil)
            FileManager.default.createFile(atPath: err.path, contents: nil)
            let output = try FileHandle(forWritingTo: out), errors = try FileHandle(forWritingTo: err)
            defer { try? output.close(); try? errors.close() }
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            process.arguments = [helper.path, "--root", root.path, "--selection", selection.path] + arguments
            process.standardOutput = output; process.standardError = errors
            process.standardInput = FileHandle.nullDevice
            try process.run(); process.waitUntilExit()
            guard process.terminationStatus == 0 else {
                let message = (try? String(contentsOf: err, encoding: .utf8)) ?? "Package operation failed."
                throw ReleaseError.invalid(message.trimmingCharacters(in: .whitespacesAndNewlines))
            }
            return try Data(contentsOf: out)
        }.value
    }

    /// Install only the command helper, never runtime packages or game data.
    public func installCommandLineTools() async throws {
        _ = try await command(["install-tools"])
    }

    public func list() async throws -> Listing { try JSONDecoder().decode(Listing.self, from: await command(["list"])) }
    public func snapshot(recipe: URL? = nil, only: [String] = [], label: String? = nil) async throws -> LaunchStack {
        var arguments = ["snapshot"]
        if let recipe { arguments.append(recipe.path) }
        for package in only { arguments += ["--only", package] }
        if let label, !label.isEmpty { arguments += ["--label", label] }
        return try JSONDecoder().decode(LaunchStack.self, from: await command(arguments))
    }
    public func activate(_ id: String) async throws { _ = try await command(["activate", id]) }
    public func select(_ document: URL) async throws { _ = try await command(["select", document.path]) }
    public func useRelease(_ installed: InstalledComponentRelease) async throws {
        _ = try await command(["use-release", installed.directory.path, "--manifest-sha256", installed.manifestSHA256])
    }
    public func clearPreparedRoute() async throws { _ = try await command(["clear-route"]) }
    public func clear() async throws { _ = try await command(["clear"]) }
    public func pin(_ id: String, name: String) async throws { _ = try await command(["pin", id, name]) }
    public func unpin(_ name: String) async throws { _ = try await command(["unpin", name]) }
    public func override(profile: String, package: String, stack: String, reason: String) async throws {
        _ = try await command(["override", profile, package, "--from-stack", stack, "--reason", reason])
    }
    public func clearOverride(profile: String, package: String) async throws {
        _ = try await command(["clear-override", profile, package])
    }
    public func prune(apply: Bool = false) async throws -> PrunePlan {
        try JSONDecoder().decode(PrunePlan.self, from: await command(["prune"] + (apply ? ["--apply"] : [])))
    }
}
