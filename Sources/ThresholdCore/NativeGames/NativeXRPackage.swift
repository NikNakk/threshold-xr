import CryptoKit
import Foundation

/// A build of threshold-native-xr (its `scripts/package.py`): a library that
/// draws a Mac game's views from OpenXR, the definitions of the games it knows
/// and each game's settings. Threshold XR works without one; its games are then
/// not listed.
public struct NativeXRPackage: Sendable, Hashable {
    public struct Manifest: Sendable, Hashable, Decodable {
        public var schema: String
        public var version: String
        public var library: String
        public var games: [String]
        /// SHA-256 of every file, by path inside the package.
        public var files: [String: String]
    }

    public static let schema = "threshold-xr/native-xr-package-1"
    public static let manifestName = "native-xr.json"

    public var directory: URL
    public var source: ArtifactSource
    public var manifest: Manifest

    public var manifestURL: URL { directory.appending(path: Self.manifestName) }
    public var library: URL { directory.appending(path: manifest.library) }
    public func definition(of game: String) -> URL { directory.appending(path: "games/\(game).json") }
    public func settings(of game: String) -> URL { directory.appending(path: "settings/\(game).json") }

    /// Where `scripts/package.py --install` puts one.
    public static func installedDirectory(home: URL) -> URL {
        home.appending(path: "Library/Application Support/Threshold XR/Native XR")
    }

    public enum Problem: Error, LocalizedError, Sendable, Equatable {
        case unreadable(String)
        case changed(String)

        public var errorDescription: String? {
            switch self {
            case let .unreadable(path): return "The native games package at \(path) could not be read."
            case let .changed(file): return "The native games package was changed (\(file)). Reload the list, or install the package again."
            }
        }
    }

    /// An override is the only candidate when there is one. Otherwise the selected
    /// stack's, the installed one, then a developer build.
    static func candidates(context: DiscoveryContext) -> [(URL, ArtifactSource)] {
        func directory(_ url: URL) -> URL { url.lastPathComponent == manifestName ? url.deletingLastPathComponent() : url }
        if let override = context.override(for: .nativeXR) { return [(directory(override), .userOverride)] }
        var found: [(URL, ArtifactSource)] = []
        if let selected = SelectedRuntime.read(context: context).nativeXR { found.append((directory(selected), .launchProfile)) }
        found.append((installedDirectory(home: context.homeDirectory), .knownLocation))
        found.append((context.workspace("threshold-native-xr/build/native-xr"), .workspace))
        return found
    }

    /// The package in use, or nil when there is none. Throws when the first one
    /// found cannot be used, rather than falling back to another silently.
    public static func locate(context: DiscoveryContext) throws -> NativeXRPackage? {
        for (directory, source) in candidates(context: context) {
            let url = directory.appending(path: manifestName)
            guard FileProbe.exists(url) else { continue }
            return try read(directory, source: source)
        }
        return nil
    }

    public static func read(_ directory: URL, source: ArtifactSource) throws -> NativeXRPackage {
        let url = directory.appending(path: manifestName)
        guard let data = try? Data(contentsOf: url),
              let manifest = try? JSONDecoder().decode(Manifest.self, from: data),
              manifest.schema == schema,
              manifest.files[manifest.library] != nil,
              (manifest.files.keys + manifest.games.map { "games/\($0).json" }).allSatisfy(isInside),
              manifest.games.allSatisfy({ manifest.files["games/\($0).json"] != nil && manifest.files["settings/\($0).json"] != nil })
        else { throw Problem.unreadable(directory.path) }
        return NativeXRPackage(directory: directory, source: source, manifest: manifest)
    }

    private static func isInside(_ path: String) -> Bool {
        !path.hasPrefix("/") && !path.split(separator: "/").contains("..")
    }

    /// Checks the library, and what it reads for one game, against the manifest.
    public func verify(game: String) throws {
        let used = manifest.files.keys.filter {
            $0 == manifest.library || $0.hasPrefix("games/\(game).") || $0 == "settings/\(game).json"
        }
        for path in used.sorted() {
            guard let data = try? Data(contentsOf: directory.appending(path: path)),
                  SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == manifest.files[path]
            else { throw Problem.changed(path) }
        }
    }
}

/// What the selected launch stack says a native OpenXR application should use.
struct SelectedRuntime: Sendable, Equatable {
    var runtimeJSON: URL?
    var loader: URL?
    var nativeXR: URL?

    static func read(context: DiscoveryContext) -> SelectedRuntime {
        let path = context.environment["THRESHOLD_LAUNCH_STACK"].map(context.expand)
            ?? LaunchStack.selectedURL(home: context.homeDirectory)
        let native = FileProbe.readJSONObject(path)?["native"] as? [String: Any]
        let components = native?["components"] as? [String: String] ?? [:]
        func url(_ path: String?) -> URL? { path.map { URL(fileURLWithPath: $0) } }
        return SelectedRuntime(runtimeJSON: url(native?["runtime_json"] as? String), loader: url(components["openxr_loader"]),
                               nativeXR: url(components["native_xr"]))
    }
}
