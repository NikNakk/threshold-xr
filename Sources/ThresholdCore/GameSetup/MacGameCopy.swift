import Foundation

extension GameRecipe {
    /// A Mac game whose mod changes the game's own files, so VR runs from a separate copy of the app and
    /// the player's copy stays as Steam installed it.
    public struct MacCopy: Sendable, Hashable, Decodable {
        public struct Patch: Sendable, Hashable, Decodable {
            /// The file inside the app, which must be one of the originals.
            public var path: String
            /// The mod's file holding the patch, in bsdiff's format.
            public var file: String
            /// What the file must be afterwards.
            public var sha256: String
        }

        /// The player's desktop saves, copied once so VR starts from the same place.
        public struct Saves: Sendable, Hashable, Decodable {
            /// Where the mod keeps its own, in the game's data folder.
            public var folder: String
            /// Where the game keeps them, in the home folder.
            public var importFrom: String
            public var prefix: String

            enum CodingKeys: String, CodingKey {
                case folder, prefix
                case importFrom = "import_from"
            }
        }

        /// The app in the game's folder, and the copy's name without `.app`.
        public var app: String
        public var name: String
        public var bundleID: String
        /// The game's processor type, which the OpenXR runtime has to match.
        public var architecture: String
        public var openXRName: String
        /// Files that show this is the version tested, by path inside the app.
        public var originals: [String: String]
        public var patches: [Patch]
        /// Where each of the mod's files goes, by path inside the app.
        public var additions: [String: String]
        /// Links to make inside the app, and the file inside the app each leads to.
        public var links: [String: String]
        public var arguments: [String]
        public var saves: Saves?

        enum CodingKeys: String, CodingKey {
            case app, name, architecture, originals, patches, additions, links, arguments, saves
            case bundleID = "bundle_id"
            case openXRName = "openxr_name"
        }

        static func isSafe(_ path: String) -> Bool {
            !path.isEmpty && path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy { !["", ".", ".."].contains($0) }
                && !path.contains { $0.isNewline }
        }

        func isValid(files: Set<String>) -> Bool {
            let written = patches.map(\.path) + additions.keys + links.keys
            return ReleaseRepository.token(name) && !name.hasPrefix(".") && ReleaseRepository.token(bundleID)
                && app.hasSuffix(".app") && Self.isSafe(app) && !openXRName.isEmpty
                && ["arm64", "x86_64"].contains(architecture)
                && (written + links.values + originals.keys).allSatisfy(Self.isSafe) && Set(written).count == written.count
                && originals.values.allSatisfy(ReleaseRepository.isDigest)
                && patches.allSatisfy { originals[$0.path] != nil && files.contains($0.file) && ReleaseRepository.isDigest($0.sha256) }
                && additions.values.allSatisfy(files.contains)
                && (saves.map { Self.isSafe($0.folder) && Self.isSafe($0.importFrom) && !$0.prefix.isEmpty } ?? true)
        }
    }
}

/// The separate VR copy of a Mac game: where it is, making it, and starting it.
struct MacGameCopy {
    let recipe: GameRecipe
    let mac: GameRecipe.MacCopy
    let installFolder: URL
    let home: URL
    /// The game's own folder in Threshold XR's data, for saves and logs. Removing the mod leaves it.
    let data: URL

    /// Beside the game, so on an APFS drive the copy shares the game's storage and takes seconds.
    var folder: URL {
        installFolder.deletingLastPathComponent().appending(path: "\(recipe.name) VR (Threshold XR)")
    }
    var app: URL { folder.appending(path: "\(mac.name).app") }
    var executable: URL { app.appending(path: "Contents/MacOS/\(recipe.executable)") }
    private var original: URL { installFolder.appending(path: mac.app) }

    /// What the finished copy must hold, by path inside the app.
    private var expected: [String: String] {
        let assets = Dictionary(uniqueKeysWithValues: recipe.mod.files.map { ($0.path, $0.sha256) })
        var files = mac.originals
        for patch in mac.patches { files[patch.path] = patch.sha256 }
        for (path, asset) in mac.additions { files[path] = assets[asset] }
        return files
    }

    func modStatus(_ state: GameSetup.State) -> GameSetup.ModStatus {
        guard let version = state.version else {
            return FileProbe.exists(folder) ? .blocked([folder.lastPathComponent]) : .notInstalled
        }
        let wrong = state.files.filter { path, sha256 in
            let file = app.appending(path: path)
            return !FileProbe.exists(file) || (try? ReleaseInstaller.fileDigest(file)) != sha256
        }
        if !wrong.isEmpty { return .needsRepair(wrong.keys.map { URL(fileURLWithPath: $0).lastPathComponent }.sorted()) }
        return version == recipe.mod.version ? .installed : .updateAvailable(from: version)
    }

    /// Makes the copy, and puts it in place of an earlier one only once every file is right. `commit` saves
    /// the record; if it fails, the earlier copy goes back.
    func install(assets: [String: URL], replacing: Bool, commit: ([String: String]) throws -> Void) throws {
        for (path, sha256) in mac.originals {
            guard (try? ReleaseInstaller.fileDigest(original.appending(path: path))) == sha256 else {
                throw ReleaseError.invalid("\(recipe.name) isn't the version tested, or its files were changed (\(path)). Steam can check them under Properties → Installed Files.")
            }
        }
        let files = FileManager.default
        guard replacing || !FileProbe.exists(folder) else {
            throw ReleaseError.invalid("There is already a folder called “\(folder.lastPathComponent)” that Threshold XR didn't make.")
        }
        let work = folder.deletingLastPathComponent().appending(path: ".threshold-xr-\(UUID().uuidString)")
        let new = work.appending(path: "new"), old = work.appending(path: "old")
        try files.createDirectory(at: new, withIntermediateDirectories: true)
        var isDone = false
        // An earlier copy that couldn't go back is kept rather than deleted.
        defer { if isDone || !FileProbe.exists(old) { try? files.removeItem(at: work) } }

        let copy = new.appending(path: "\(mac.name).app")
        try files.copyItem(at: original, to: copy)
        for patch in mac.patches {
            let target = copy.appending(path: patch.path), result = work.appending(path: "patched")
            try Self.patch(original.appending(path: patch.path), with: assets[patch.file]!, to: result)
            try files.removeItem(at: target)
            try files.moveItem(at: result, to: target)
        }
        for (path, asset) in mac.additions {
            let target = copy.appending(path: path)
            try files.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            if FileProbe.exists(target) { try files.removeItem(at: target) }
            try files.copyItem(at: assets[asset]!, to: target)
        }
        for (path, destination) in mac.links {
            let link = copy.appending(path: path)
            try files.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
            let up = String(repeating: "../", count: path.split(separator: "/").count - 1)
            try files.createSymbolicLink(atPath: link.path, withDestinationPath: up + destination)
        }
        try rename(copy)
        // The game asks Steam to start it instead unless its app ID is beside it.
        try Data("\(recipe.steamAppID)\n".utf8).write(to: new.appending(path: "steam_appid.txt"))
        for (path, sha256) in expected where try ReleaseInstaller.fileDigest(copy.appending(path: path)) != sha256 {
            throw ReleaseError.invalid("\(path) didn't come out as tested, so nothing was installed.")
        }
        try importSaves()

        let hadCopy = FileProbe.exists(folder)
        if hadCopy { try files.moveItem(at: folder, to: old) }
        do {
            try files.moveItem(at: new, to: folder)
            try commit(expected)
        } catch {
            if FileProbe.exists(folder) { try? files.removeItem(at: folder) }
            if hadCopy { try? files.moveItem(at: old, to: folder) }
            throw error
        }
        isDone = true
    }

    private static func patch(_ file: URL, with patch: URL, to result: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/bspatch")
        process.arguments = [file.path, result.path, patch.path]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw ReleaseError.invalid("\(file.lastPathComponent) could not be changed for VR.")
        }
    }

    /// Its own identity, so macOS keeps its preferences and windows apart from the player's copy.
    private func rename(_ copy: URL) throws {
        let file = copy.appending(path: "Contents/Info.plist")
        var format = PropertyListSerialization.PropertyListFormat.xml
        guard var info = try PropertyListSerialization.propertyList(from: Data(contentsOf: file), format: &format) as? [String: Any] else {
            throw ReleaseError.invalid("\(mac.app) has no readable Info.plist.")
        }
        info["CFBundleIdentifier"] = mac.bundleID
        info["CFBundleName"] = mac.name
        try PropertyListSerialization.data(fromPropertyList: info, format: format, options: 0).write(to: file)
    }

    private func importSaves() throws {
        guard let saves = mac.saves else { return }
        let folder = data.appending(path: saves.folder)
        guard !FileProbe.exists(folder) else { return }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for file in FileProbe.directoryContents(home.appending(path: saves.importFrom)) where file.lastPathComponent.hasPrefix(saves.prefix) {
            try FileManager.default.copyItem(at: file, to: folder.appending(path: file.lastPathComponent))
        }
    }

    /// Deletes the copy, or moves it to the Trash if anything else was put beside it.
    func remove() throws {
        guard FileProbe.exists(folder) else { return }
        let ours: Set = ["\(mac.name).app", "steam_appid.txt", ".DS_Store"]
        if try FileManager.default.contentsOfDirectory(atPath: folder.path).allSatisfy(ours.contains) {
            try FileManager.default.removeItem(at: folder)
        } else {
            try FileManager.default.trashItem(at: folder, resultingItemURL: nil)
        }
    }

    /// The copy as something to run, with the runtime for the game's own processor type.
    func target(_ target: LaunchTarget, environment: [String: String]) throws -> LaunchTarget {
        guard let selected = environment["XR_RUNTIME_JSON"], !selected.isEmpty else {
            throw LaunchError.blocked("No OpenXR runtime is selected. Finish Set Up Threshold XR first.")
        }
        let other = mac.architecture == "arm64" ? "x86_64" : "arm64"
        let runtime = selected.replacingOccurrences(of: "/macos-\(other)/", with: "/macos-\(mac.architecture)/")
        guard FileProbe.exists(URL(fileURLWithPath: runtime)) else {
            throw LaunchError.blocked("The selected version of Monado has no \(mac.architecture == "arm64" ? "Apple silicon" : "Intel") part, which \(recipe.name) needs.")
        }
        try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
        var target = target
        target.kind = .executable
        target.url = executable
        target.arguments = mac.arguments
        target.environment.merge(recipe.vr.env.mapValues { $0.replacingOccurrences(of: "{data}", with: data.path) }) { _, ours in ours }
        target.environment["XR_RUNTIME_JSON"] = runtime
        target.environment["SteamAppId"] = String(recipe.steamAppID)
        target.environment["SteamGameId"] = String(recipe.steamAppID)
        return target
    }
}
