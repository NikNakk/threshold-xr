import Foundation

/// Keep native and plugin roles separate even when they share the same library.
public struct LocalBuildFolder: Sendable {
    public typealias Native = LocalBuildOverrides.Component
    public typealias Windows = NotProtonComponentStore.Role
    public var native: [Native: [URL]] = [:]
    public var windows: [Windows: [URL]] = [:]

    private static func run(_ args: [String], log: (@Sendable (String) -> Void)? = nil) async throws -> Data {
        guard let script = Bundle.module.url(forResource: "local_builds", withExtension: "py", subdirectory: "PackageManager") else {
            throw ReleaseError.invalid("The local component manager is missing from this build.")
        }
        let result = try await ProcessCommandRunner(onStderr: log).run("/usr/bin/python3",
            arguments: ["-B", script.path] + args, timeout: 300)
        guard result.succeeded else {
            throw ReleaseError.invalid(result.timedOut ? "The component operation timed out." : result.combinedOutput)
        }
        return Data(result.standardOutput.utf8)
    }

    public static func scan(_ folder: URL, context: DiscoveryContext) async throws -> Self {
        let source = FileProbe.resolved(folder)
        var roots = [source]
        // Include Cargo outputs cached by earlier versions of Threshold XR.
        if FileProbe.exists(source.appending(path: "xbuild/Cargo.toml")) {
            let key = ReleaseRepository.digest(Data(source.path.utf8))
            let cache = context.home("Library/Caches/Threshold XR/xrizer/\(key)")
            if FileProbe.isDirectory(cache) { roots.append(cache) }
        }
        var results = Self()
        for root in roots {
            let data = try await run(["scan", root.path])
            for (name, paths) in try JSONDecoder().decode([String: [String]].self, from: data) {
                let urls = paths.map { URL(fileURLWithPath: $0) }
                if let key = Native(rawValue: name) {
                    results.native[key, default: []] += urls
                } else if name.hasPrefix("windows."), let role = Windows(rawValue: String(name.dropFirst(8))) {
                    results.windows[role, default: []] += urls
                }
            }
        }
        return results
    }

    static func compose(base: URL, paths: [Windows: URL], tag: String, context: DiscoveryContext,
                        uevr: URL?, log: (@Sendable (String) -> Void)?) async throws -> URL {
        let root = context.home("Library/Application Support/Threshold XR/NotProton/ComponentVersions")
        let values = Dictionary(uniqueKeysWithValues: paths.map { ($0.key.rawValue, $0.value.path) })
        let json = String(decoding: try JSONEncoder().encode(values), as: UTF8.self)
        let args = ["override", root.path, base.path, json, tag] + (uevr.map { [$0.path] } ?? [])
        struct Result: Decodable { let path: String }
        let result = try JSONDecoder().decode(Result.self, from: await run(args, log: log))
        return URL(fileURLWithPath: result.path)
    }
}
