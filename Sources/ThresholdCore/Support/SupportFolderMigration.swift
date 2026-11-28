import Foundation

/// Threshold XR keeps its data in one folder, `~/Library/Application Support/Threshold XR`.
/// Earlier tools also used `ThresholdXR` (no space) for Quest imports, user profiles,
/// backups and NotProton compositions. Several of those files record absolute paths to
/// themselves, and NotProton's installed plugin names composition paths, so the
/// migration moves the contents and leaves `ThresholdXR` as a symlink to the new folder:
/// every recorded path keeps resolving, and new paths use the new name.
public enum SupportFolderMigration {
    public static let folder = "Library/Application Support/Threshold XR"
    public static let legacyFolder = "Library/Application Support/ThresholdXR"

    public enum Outcome: Equatable, Sendable {
        /// Nothing to do: no legacy folder, or it is already the symlink.
        case none
        /// Moved these top-level items (and, for folders present in both, their children).
        case migrated([String])
    }

    @discardableResult
    public static func migrate(context: DiscoveryContext) throws -> Outcome {
        let fm = FileManager.default
        let legacy = context.home(legacyFolder)
        let current = context.home(folder)
        guard let attributes = try? fm.attributesOfItem(atPath: legacy.path) else { return .none }
        if attributes[.type] as? FileAttributeType == .typeSymbolicLink { return .none }
        guard attributes[.type] as? FileAttributeType == .typeDirectory else {
            throw ReleaseError.invalid("\(legacy.path) is not a folder; move it aside and reopen Threshold XR.")
        }
        try fm.createDirectory(at: current, withIntermediateDirectories: true)

        var moved: [String] = []
        for name in try fm.contentsOfDirectory(atPath: legacy.path).sorted() {
            let source = legacy.appending(path: name)
            let target = current.appending(path: name)
            if !fm.fileExists(atPath: target.path) {
                try fm.moveItem(at: source, to: target)
                moved.append(name)
                continue
            }
            // A folder in both (Backups, say): move its children across, keeping both
            // copies of any name that clashes.
            guard isDirectory(source), isDirectory(target) else {
                try fm.moveItem(at: source, to: unusedName(for: target))
                moved.append(name)
                continue
            }
            for child in try fm.contentsOfDirectory(atPath: source.path).sorted() {
                let destination = target.appending(path: child)
                try fm.moveItem(at: source.appending(path: child),
                                to: fm.fileExists(atPath: destination.path) ? unusedName(for: destination) : destination)
            }
            try fm.removeItem(at: source)
            moved.append(name)
        }
        // Only an empty legacy folder is replaced; anything left behind stays visible.
        guard try fm.contentsOfDirectory(atPath: legacy.path).isEmpty else {
            throw ReleaseError.invalid("Could not move everything out of \(legacy.path).")
        }
        try fm.removeItem(at: legacy)
        try fm.createSymbolicLink(atPath: legacy.path, withDestinationPath: current.lastPathComponent)
        return .migrated(moved)
    }

    private static func isDirectory(_ url: URL) -> Bool {
        var directory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &directory) && directory.boolValue
    }

    private static func unusedName(for url: URL) -> URL {
        let base = url.lastPathComponent + " (from ThresholdXR)"
        var candidate = url.deletingLastPathComponent().appending(path: base)
        var n = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = url.deletingLastPathComponent().appending(path: "\(base) \(n)")
            n += 1
        }
        return candidate
    }
}

extension DiscoveryContext {
    /// A location in Threshold XR's data folder, `~/Library/Application Support/Threshold XR`.
    public func support(_ relative: String) -> URL {
        home(SupportFolderMigration.folder).appending(path: relative)
    }
}
