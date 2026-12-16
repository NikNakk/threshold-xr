import Foundation

/// The shared path contract consumed by threshold-run and the Steam Play adapter.
/// It selects client files only; Monado service activation is a separate action.
public struct LaunchStack: Codable, Sendable {
    public var schema = "threshold-xr/launch-stack-1"
    public var id: String
    public var monadoBuildTag: String
    public var native: Native
    public var artifacts: [String: String]
    public var provenance: [Provenance]
    public var frameworkRunner: String? = nil

    /// Extension fields are preserved when a different integration reads/writes
    /// the shared contract (local package inventories, Windows routes, provenance).
    public var extra: [String: StackJSON] = [:]

    public struct Native: Codable, Sendable {
        public var components: [String: String]
        public var runtimeJSON: String
        public var guestComponents: [String: [String: String]] = [:]
        public var extra: [String: StackJSON] = [:]
        public init(components: [String: String], runtimeJSON: String,
                    guestComponents: [String: [String: String]] = [:]) {
            self.components = components; self.runtimeJSON = runtimeJSON; self.guestComponents = guestComponents
        }
        public init(from decoder: Decoder) throws {
            var fields = try [String: StackJSON](from: decoder)
            components = try fields.take("components", default: [:])
            runtimeJSON = try fields.take("runtime_json")
            guestComponents = try fields.take("guest_components", default: [:])
            extra = fields
        }
        public func encode(to encoder: Encoder) throws {
            var fields = extra
            try fields.put("components", components)
            try fields.put("runtime_json", runtimeJSON)
            if !guestComponents.isEmpty { try fields.put("guest_components", guestComponents) }
            try fields.encode(to: encoder)
        }
    }
    public struct Provenance: Codable, Sendable {
        public var component: String
        public var version: String?
        public var commit: String?
        public var manifestSHA256: String
        public var extra: [String: StackJSON] = [:]
        public init(component: String, version: String? = nil, commit: String? = nil, manifestSHA256: String) {
            self.component = component; self.version = version; self.commit = commit; self.manifestSHA256 = manifestSHA256
        }
        public init(from decoder: Decoder) throws {
            var fields = try [String: StackJSON](from: decoder)
            component = try fields.take("component")
            version = try fields.take("version", default: nil)
            commit = try fields.take("commit", default: nil)
            manifestSHA256 = try fields.take("manifest_sha256")
            extra = fields
        }
        public func encode(to encoder: Encoder) throws {
            var fields = extra
            try fields.put("component", component)
            if let version { try fields.put("version", version) }
            if let commit { try fields.put("commit", commit) }
            try fields.put("manifest_sha256", manifestSHA256)
            try fields.encode(to: encoder)
        }
    }

    public init(id: String, monadoBuildTag: String, native: Native, artifacts: [String: String] = [:],
                provenance: [Provenance] = [], frameworkRunner: String? = nil) {
        self.id = id; self.monadoBuildTag = monadoBuildTag; self.native = native
        self.artifacts = artifacts; self.provenance = provenance; self.frameworkRunner = frameworkRunner
    }
    public init(from decoder: Decoder) throws {
        var fields = try [String: StackJSON](from: decoder)
        schema = try fields.take("schema")
        guard schema == "threshold-xr/launch-stack-1" else { throw ReleaseError.invalid("Unsupported launch-stack schema.") }
        id = try fields.take("id")
        monadoBuildTag = try fields.take("monado_build_tag")
        native = try fields.take("native")
        artifacts = try fields.take("artifacts", default: [:])
        provenance = try fields.take("provenance", default: [])
        frameworkRunner = try fields.take("framework_runner", default: nil)
        extra = fields
    }
    public func encode(to encoder: Encoder) throws {
        var fields = extra
        try fields.put("schema", schema); try fields.put("id", id)
        try fields.put("monado_build_tag", monadoBuildTag); try fields.put("native", native)
        try fields.put("artifacts", artifacts); try fields.put("provenance", provenance)
        if let frameworkRunner { try fields.put("framework_runner", frameworkRunner) }
        try fields.encode(to: encoder)
    }

    public static func selectedURL(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        home.appending(path: "Library/Application Support/Threshold XR/selected-launch-stack.json")
    }

    /// Checks pinned manifests and installed file inventories before exposing paths.
    public static func resolve(_ installed: InstalledReleaseStack, root: URL) throws -> LaunchStack {
        try installed.stack.validate()
        let fm = FileManager.default
        var directories: [String: URL] = [:]
        var provenance: [Provenance] = []
        var tag: String?
        for pin in installed.stack.releases {
            // Version is derived from the validated tag, never from an unchecked path.
            let version = String(pin.tag.dropFirst("threshold-".count))
            let directory = root.appending(path: "\(pin.component)/\(version)")
            let bytes = try Data(contentsOf: directory.appending(path: "threshold-release.json"))
            guard ReleaseRepository.digest(bytes) == pin.manifestSHA256 else {
                throw ReleaseError.invalid("Installed release manifest changed for \(pin.component).")
            }
            let release = try JSONDecoder().decode(ComponentRelease.self, from: bytes)
            try release.validate(pin: pin)
            try ReleaseInstaller.verifyInstalledRelease(directory, release: release, pin: pin)
            for artifact in release.artifacts {
                directories["\(pin.component)/\(artifact.platform)"] = directory.appending(path: artifact.platform)
            }
            provenance.append(.init(component: pin.component, version: version, commit: release.commit,
                                    manifestSHA256: pin.manifestSHA256))
            if pin.component == "monado" { tag = release.provides["build_tag"] }
        }
        func required(_ component: String, _ relative: String) throws -> URL {
            guard let directory = directories[component] else { throw ReleaseError.invalid("Stack needs \(component).") }
            let path = directory.appending(path: relative)
            guard fm.fileExists(atPath: path.path) else { throw ReleaseError.invalid("Missing installed file: \(path.path)") }
            return path
        }
        let runtime = try required("monado/macos-arm64", "share/openxr/1/openxr_monado.json")
        let xrizer = try required("xrizer/macos-arm64", "libxrizer.dylib")
        guard let tag, let kk = directories["kosmickrisp/macos-arm64"] else {
            throw ReleaseError.invalid("Native launch stacks need Monado, xrizer and KosmicKrisp.")
        }
        let enumerator = fm.enumerator(at: kk, includingPropertiesForKeys: [.isRegularFileKey])
        let icds = (enumerator?.allObjects as? [URL] ?? []).filter {
            $0.pathExtension == "json" && $0.lastPathComponent.lowercased().contains("kosmickrisp") &&
            (FileProbe.readJSONObject($0)?["ICD"] as? [String: Any])?["library_path"] is String
        }
        guard icds.count == 1 else { throw ReleaseError.invalid("Expected one installed KosmicKrisp ICD.") }
        var components = ["xrizer": xrizer.path, "kk_icd": icds[0].path, "monado_client_manifest": runtime.path]
        // Component releases can provide the native hosts and GLES backend. Prefer
        // packaged loaders when present, otherwise retain the profile's adopted loaders.
        for (name, library) in [("openxr_loader", "libopenxr_loader.dylib"), ("vulkan_loader", "libvulkan.1.dylib")] {
            for key in ["monado/macos-arm64", "kosmickrisp/macos-arm64", "xrizer/macos-arm64"] {
                if let candidate = directories[key]?.appending(path: "lib/\(library)"), fm.fileExists(atPath: candidate.path) {
                    components[name] = candidate.path
                    break
                }
            }
        }
        var guests: [String: [String: String]] = [:]
        var frameworkRunner: String?
        if let runtime = directories["threshold-runtime/macos-arm64"] {
            let android = runtime.appending(path: "bin/quest_host")
            let linux = runtime.appending(path: "bin/alyx_host")
            let runner = runtime.appending(path: "bin/threshold-run")
            guard fm.isExecutableFile(atPath: android.path), fm.isExecutableFile(atPath: linux.path), fm.isExecutableFile(atPath: runner.path) else {
                throw ReleaseError.invalid("The native runtime release must include both Android and Linux hosts.")
            }
            frameworkRunner = runner.path
            guests["android"] = ["host": android.path]
            guests["linux"] = ["host": linux.path]
        }
        if let driver = directories["kosmickrisp/macos-arm64"], fm.fileExists(atPath: driver.appending(path: "zink/src/egl/libEGL.dylib").path) {
            guests["android", default: [:]]["zink"] = driver.appending(path: "zink").path
        }
        return LaunchStack(id: installed.id, monadoBuildTag: tag,
                           native: Native(components: components, runtimeJSON: runtime.path, guestComponents: guests),
                           artifacts: directories.mapValues(\.path), provenance: provenance, frameworkRunner: frameworkRunner)
    }

    /// Prepared Steam profiles are independent of the managed NotProton plugin.
    /// Carry only the verified route, never the old stack's native paths or pins.
    mutating func keepPreparedRoute(from selection: URL) throws {
        guard FileProbe.exists(selection) else { return }
        let data = try Data(contentsOf: selection)
        guard let rootFields = try? JSONDecoder().decode([String: StackJSON].self, from: data) else { return }
        let routeLayer: [String: StackJSON]
        let routeData: Data
        if rootFields["windows_xr"] != nil || rootFields["steam_play"] != nil {
            routeLayer = rootFields
            routeData = data
        } else if case let .object(baseFields)? = rootFields[LocalBuildOverrides.baseKey],
                  baseFields["windows_xr"] != nil || baseFields["steam_play"] != nil {
            // A temporary local Monado override hides the route in local_build_base.
            routeLayer = baseFields
            routeData = try JSONEncoder().encode(baseFields)
        } else {
            return
        }
        guard routeLayer["monado_build_tag"] == .string(monadoBuildTag) else {
            throw ReleaseError.invalid("The prepared Steam profile requires another Monado version. In Developer → Advanced Setup → Standalone Wine and Legacy Steam, clear the prepared Windows XR profile before switching stacks.")
        }
        let profile = try PreparedWindowsXRProfile(data: routeData)
        let key = profile.integration == .windowsSteam ? "windows_xr" : "steam_play"
        extra["windows_xr"] = nil
        extra["steam_play"] = nil
        extra[key] = routeLayer[key]
        extra["native_stack_id"] = .string(id)
    }

    /// Older releases omit threshold-runtime. Keep the hosts
    /// and runner of the selection being replaced, when they still exist, so a developer's
    /// runtime profiles keep resolving after a published stack is activated.
    mutating func keepRuntimeHosts(from selection: URL) {
        guard frameworkRunner == nil, let data = try? Data(contentsOf: selection),
              let current = try? JSONDecoder().decode(LaunchStack.self, from: data),
              let previous = try? LocalBuildOverrides.baseStack(current) else { return }
        let fm = FileManager.default
        for (guest, components) in previous.native.guestComponents {
            guard native.guestComponents[guest]?["host"] == nil, let host = components["host"],
                  host.hasPrefix("/"), fm.isExecutableFile(atPath: host) else { continue }
            native.guestComponents[guest, default: [:]]["host"] = host
        }
        if let runner = previous.frameworkRunner, runner.hasPrefix("/"), fm.isExecutableFile(atPath: runner) {
            frameworkRunner = runner
        }
    }

    public func write(to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try encoder.encode(self).write(to: url, options: .atomic)
    }
}

/// Lossless JSON extension values shared by local builds, releases and launch routes.
public enum StackJSON: Codable, Sendable, Equatable {
    case object([String: StackJSON]), array([StackJSON]), string(String), number(Double), bool(Bool), null
    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let v = try? c.decode(Bool.self) { self = .bool(v) }
        else if let v = try? c.decode(String.self) { self = .string(v) }
        else if let v = try? c.decode(Double.self) { self = .number(v) }
        else if let v = try? c.decode([String: StackJSON].self) { self = .object(v) }
        else { self = .array(try c.decode([StackJSON].self)) }
    }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case let .object(v): try c.encode(v)
        case let .array(v): try c.encode(v)
        case let .string(v): try c.encode(v)
        case let .number(v): try c.encode(v)
        case let .bool(v): try c.encode(v)
        case .null: try c.encodeNil()
        }
    }
}

private extension Dictionary where Key == String, Value == StackJSON {
    mutating func take<T: Decodable>(_ key: String) throws -> T {
        guard let value = removeValue(forKey: key) else { throw ReleaseError.invalid("Missing launch-stack field: \(key)") }
        return try JSONDecoder().decode(T.self, from: JSONEncoder().encode(value))
    }
    mutating func take<T: Decodable>(_ key: String, default fallback: T) throws -> T {
        guard self[key] != nil else { return fallback }
        return try take(key)
    }
    mutating func put<T: Encodable>(_ key: String, _ value: T) throws {
        self[key] = try JSONDecoder().decode(StackJSON.self, from: JSONEncoder().encode(value))
    }
}
