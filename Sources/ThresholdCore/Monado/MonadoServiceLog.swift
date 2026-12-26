import Darwin
import Foundation

/// Keeps Monado's service logs from growing without end: launchd only ever adds to them.
public enum MonadoServiceLog {
    public static let maxBytes = 50 * 1024 * 1024
    /// Enough for several sessions, so the latest are still there to look into.
    public static let keptBytes = 20 * 1024 * 1024

    /// Cuts a log that has passed `maxBytes` down to its last `keptBytes`, from the start of a line.
    /// Returns whether it changed. Call this only while the service is stopped.
    @discardableResult
    public static func shorten(_ log: URL, maxBytes: Int = maxBytes, keptBytes: Int = keptBytes) -> Bool {
        // The file stays the same one, and is written like launchd writes it. If the service starts
        // meanwhile, its lines are added beside these instead of being overwritten.
        let file = open(log.path, O_RDWR | O_APPEND | O_NOFOLLOW | O_CLOEXEC)
        guard file >= 0 else { return false }
        defer { close(file) }
        var info = stat()
        guard fstat(file, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size > maxBytes,
              keptBytes < maxBytes else { return false }

        var kept = Data(count: keptBytes)
        var read = 0
        while read < keptBytes {
            let count = kept.withUnsafeMutableBytes { pread(file, $0.baseAddress! + read, keptBytes - read, info.st_size - off_t(keptBytes - read)) }
            guard count > 0 else { return false }
            read += count
        }
        if let newline = kept.firstIndex(of: UInt8(ascii: "\n")) { kept.removeSubrange(...newline) }
        guard ftruncate(file, 0) == 0 else { return false }
        var written = 0
        kept = Data(" INFO Threshold XR removed the older part of this log.\n".utf8) + kept
        while written < kept.count {
            let count = kept.withUnsafeBytes { write(file, $0.baseAddress! + written, kept.count - written) }
            guard count > 0 else { break }
            written += count
        }
        // The app shows when the service last wrote to it.
        var times = [info.st_atimespec, info.st_mtimespec]
        futimens(file, &times)
        return true
    }
}
