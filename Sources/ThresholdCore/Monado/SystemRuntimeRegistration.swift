import Foundation

/// Registers the Monado that Threshold XR uses as the system OpenXR runtime.
///
/// The system registration links to a manifest in Threshold XR's own folder, with absolute
/// library paths. Threshold XR rewrites that manifest when its Monado changes (a stack
/// activation or rollback), so the system registration follows without asking again.
public enum SystemRuntimeRegistration {
    public static let backupSuffix = ".before-threshold-xr"

    public static func manifestURL(context: DiscoveryContext) -> URL {
        context.support("OpenXR/active_runtime.json")
    }

    /// Whether this system registration is the one Threshold XR maintains.
    public static func isManaged(_ registration: OpenXRRegistration, context: DiscoveryContext) -> Bool {
        guard let active = registration.activeRuntime, let target = active.symlinkTarget else { return false }
        return URL(fileURLWithPath: target).standardizedFileURL.path == manifestURL(context: context).standardizedFileURL.path
    }

    /// The folder to register in: where the loader currently finds its active runtime, else
    /// /usr/local/share/openxr/1, which is where this Mac's loader looks.
    public static func targetDirectory(_ registration: OpenXRRegistration) -> URL {
        registration.activeRuntime?.url.deletingLastPathComponent()
            ?? URL(fileURLWithPath: "/usr/local/share/openxr/1")
    }

    public static func manifestData(for runtime: OpenXRRuntimeManifest) throws -> Data {
        guard let library = runtime.libraryURL, FileProbe.exists(library) else {
            throw ApplicationEditingError.invalid("The Monado runtime library is missing.")
        }
        var fields: [String: String] = ["name": runtime.name ?? "Monado", "library_path": FileProbe.resolved(library).path]
        if let libmonado = runtime.libmonadoURL { fields["MND_libmonado_path"] = FileProbe.resolved(libmonado).path }
        let object: [String: Any] = ["file_format_version": runtime.fileFormatVersion ?? "1.0.0", "runtime": fields]
        return try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
    }

    /// Writes the managed manifest for `runtime`. Returns whether it changed.
    @discardableResult
    public static func write(_ runtime: OpenXRRuntimeManifest, context: DiscoveryContext) throws -> Bool {
        let url = manifestURL(context: context)
        let data = try manifestData(for: runtime)
        if (try? Data(contentsOf: url)) == data { return false }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
        return true
    }

    /// Keeps an existing managed manifest in step with the Monado Threshold XR uses. Does
    /// nothing until the user has registered it.
    @discardableResult
    public static func sync(_ runtime: OpenXRRuntimeManifest?, context: DiscoveryContext) throws -> Bool {
        guard let runtime, FileProbe.exists(manifestURL(context: context)) else { return false }
        return try write(runtime, context: context)
    }

    /// A shell script, to run as an administrator, that links both active runtime files in
    /// `directory` to `manifest`, keeping any previous file beside it.
    public static func installScript(manifest: URL, directory: URL) -> String {
        """
        set -e
        directory=\(quoted(directory.path))
        manifest=\(quoted(manifest.path))
        mkdir -p "$directory"
        for name in active_runtime.json active_runtime.aarch64.json; do
          file="$directory/$name"
          if { [ -e "$file" ] || [ -L "$file" ]; } && [ "$(readlink "$file" || true)" != "$manifest" ]; then
            backup="$file\(backupSuffix)"
            if [ -e "$backup" ] || [ -L "$backup" ]; then backup="$backup-$(date +%Y%m%d%H%M%S)"; fi
            mv "$file" "$backup"
          fi
          ln -sfn "$manifest" "$file"
        done
        """
    }

    static func quoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
