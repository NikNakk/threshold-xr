import Darwin
import Foundation

/// `threshold-xr-service headset-audio`. The running app keeps the audio route,
/// the tap and its recording permission, so the command asks it over a socket
/// that only this user can open. This works while the Mac is locked.
public enum HeadsetAudioCommand: Codable, Equatable, Sendable {
    case status, mute, unmute, use, release
    case volume(Float)

    public static let usage = """
        Usage: threshold-xr-service headset-audio COMMAND

          status         Show the headset output and whether its sound is muted
          mute           Mute the headset, and keep it muted until unmute or release
          unmute         Restore the headset's sound
          volume 0-100   Set the headset's volume
          use            Send Mac sound to the headset, at its saved volume and mute
          release        Stop controlling headset sound and restore the previous output

        Threshold XR must be open. If the headset is not the current output, mute and
        volume are saved and apply the next time Threshold XR sends sound to it.
        """

    public struct UsageError: LocalizedError, Equatable {
        public var errorDescription: String? { HeadsetAudioCommand.usage }
    }

    public static func parse(_ args: [String]) throws -> HeadsetAudioCommand {
        switch args.first {
        case "status" where args.count == 1: return .status
        case "mute" where args.count == 1: return .mute
        case "unmute" where args.count == 1: return .unmute
        case "use" where args.count == 1: return .use
        case "release" where args.count == 1: return .release
        case "volume" where args.count == 2:
            guard let percent = Int(args[1]), 0...100 ~= percent else { throw UsageError() }
            return .volume(Float(percent) / 100)
        default: throw UsageError()
        }
    }

    /// Sends the command, then waits for a route change to settle.
    public func run(directory: URL) throws -> HeadsetAudioReport {
        var report = try HeadsetAudioSocket.request(self, at: HeadsetAudioSocket.url(in: directory))
        let deadline = DispatchTime.now() + .seconds(3)
        while self != .status, report.switching, DispatchTime.now() < deadline {
            Thread.sleep(forTimeInterval: 0.1)
            report = try HeadsetAudioSocket.request(.status, at: HeadsetAudioSocket.url(in: directory))
        }
        return report
    }

    /// Why the command did not do what it says, if so.
    public func failure(in report: HeadsetAudioReport) -> String? {
        if self == .status || self == .release { return nil }
        if let error = report.error { return error }
        guard report.device != nil else { return "No headset audio output is connected." }
        switch self {
        case .mute where report.isDefaultOutput && !report.silent: return "The headset is not muted: \(report.routing)."
        case .use where !report.managing: return "Threshold XR is not sending sound to the headset: \(report.routing)."
        default: return nil
        }
    }
}

public struct HeadsetAudioReport: Codable, Equatable, Sendable {
    public var device: String?
    public var isDefaultOutput: Bool
    public var managing: Bool
    public var switching: Bool
    public var muted: Bool
    public var volume: Float
    /// The mute reaches the device now, rather than being saved for later.
    public var silent: Bool
    public var routing: String
    public var error: String?

    init(_ state: HeadsetAudioState) {
        let selected = state.selectedDevice
        device = selected?.name
        isDefaultOutput = selected != nil && selected?.uid == state.defaultOutputUID
        managing = state.managingOutput
        switching = state.wantsOutput && !state.managingOutput && selected != nil && state.error == nil
        muted = state.level.muted
        volume = state.level.volume
        silent = muted && managing && (selected?.nativeMute == true || state.tapStatus == .running)
        routing = state.routingStatus
        error = state.error
    }

    public var summary: String {
        guard let device else { return "Headset output: not connected" }
        let mute = !muted ? "off" : silent ? "on" : "saved, but not applied until Threshold XR controls the output"
        return """
            Headset output: \(device)\(isDefaultOutput ? " (current macOS output)" : "")
            Controlled by Threshold XR: \(managing ? "yes" : "no")
            Mute: \(mute)
            Volume: \(Int((volume * 100).rounded()))%
            """
    }
}

/// One JSON line each way per connection.
enum HeadsetAudioSocket {
    static let limit = 4096

    static func url(in directory: URL) -> URL { directory.appending(path: "control.sock") }

    static func request(_ command: HeadsetAudioCommand, at url: URL) throws -> HeadsetAudioReport {
        let fd = try open(url) { connect($0, $1, $2) }
        defer { close(fd) }
        guard write(try JSONEncoder().encode(command), to: fd), let reply = read(from: fd) else {
            throw HeadsetAudioError.unavailable("Threshold XR did not answer.")
        }
        return try JSONDecoder().decode(HeadsetAudioReport.self, from: reply)
    }

    /// Creates a socket and passes its address to `connect` or `bind`.
    static func open(_ url: URL, _ use: (Int32, UnsafePointer<sockaddr>, socklen_t) -> Int32) throws -> Int32 {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let path = Array(url.path.utf8)
        guard path.count < MemoryLayout.size(ofValue: address.sun_path) else {
            throw HeadsetAudioError.unavailable("The headset audio control path is too long.")
        }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path) }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        configure(fd)
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                use(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0 else {
            let code = errno
            close(fd)
            if code == ENOENT || code == ECONNREFUSED {
                throw HeadsetAudioError.unavailable(
                    "Threshold XR is not open, or is a version without headset audio commands. Open the current version and try again.")
            }
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        return fd
    }

    /// A stuck peer must not hang either side, and a closed one must not raise SIGPIPE.
    static func configure(_ fd: Int32) {
        var timeout = timeval(tv_sec: 2, tv_usec: 0), on: Int32 = 1
        let size = socklen_t(MemoryLayout<timeval>.size)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, size)
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, size)
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
    }

    static func write(_ message: Data, to fd: Int32) -> Bool {
        let data = message + [10]
        var sent = 0
        while sent < data.count {
            let count = data.withUnsafeBytes { Darwin.write(fd, $0.baseAddress! + sent, data.count - sent) }
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { return false }
            sent += count
        }
        return true
    }

    static func read(from fd: Int32) -> Data? {
        var data = Data(), buffer = [UInt8](repeating: 0, count: 512)
        while data.count < limit {
            let count = Darwin.read(fd, &buffer, buffer.count)
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { return nil }
            data.append(contentsOf: buffer[..<count])
            if let end = data.firstIndex(of: 10) { return data[..<end] }
        }
        return nil
    }
}

/// The app's side. Only the instance holding the audio ownership lock starts one,
/// so an existing socket file is always left over from an earlier run.
final class HeadsetAudioServer: @unchecked Sendable {
    private let source: any DispatchSourceRead
    private let url: URL

    init(url: URL, handler: @escaping @Sendable (HeadsetAudioCommand) -> HeadsetAudioReport) throws {
        self.url = url
        unlink(url.path)
        let listener = try HeadsetAudioSocket.open(url) { bind($0, $1, $2) }
        guard chmod(url.path, 0o600) == 0, listen(listener, 4) == 0 else {
            let code = errno
            close(listener)
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        _ = fcntl(listener, F_SETFL, O_NONBLOCK)
        source = DispatchSource.makeReadSource(
            fileDescriptor: listener, queue: DispatchQueue(label: "com.thresholdxr.headset-audio-control"))
        source.setEventHandler {
            let fd = accept(listener, nil, nil)
            guard fd >= 0 else { return }
            defer { close(fd) }
            // Accepted sockets inherit O_NONBLOCK.
            _ = fcntl(fd, F_SETFL, 0)
            HeadsetAudioSocket.configure(fd)
            var user = uid_t.max, group = gid_t.max
            guard getpeereid(fd, &user, &group) == 0, user == getuid(),
                  let message = HeadsetAudioSocket.read(from: fd),
                  let command = try? JSONDecoder().decode(HeadsetAudioCommand.self, from: message),
                  let reply = try? JSONEncoder().encode(handler(command)) else { return }
            _ = HeadsetAudioSocket.write(reply, to: fd)
        }
        source.setCancelHandler { close(listener) }
        source.resume()
    }

    func stop() {
        unlink(url.path)
        source.cancel()
    }
}
