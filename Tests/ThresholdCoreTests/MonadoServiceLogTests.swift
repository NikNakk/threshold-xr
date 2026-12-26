import Foundation
import Testing
@testable import ThresholdCore

struct MonadoServiceLogTests {
    @Test func keepsTheEndOfALongLog() throws {
        let home = try TemporaryDirectory()
        let lines = (0 ..< 1000).map { "line \($0)\n" }
        let log = try home.write("service.log", lines.joined())
        // Like launchd, which has the file open for appending.
        let writer = try FileHandle(forWritingTo: log)
        _ = fcntl(writer.fileDescriptor, F_SETFL, O_APPEND)
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: log.path)

        #expect(!MonadoServiceLog.shorten(log, maxBytes: 100_000, keptBytes: 95), "short enough")
        #expect(MonadoServiceLog.shorten(log, maxBytes: 5000, keptBytes: 95))
        #expect(FileProbe.modificationDate(log) == date)
        try writer.write(contentsOf: Data("next run\n".utf8))
        let text = try String(contentsOf: log, encoding: .utf8)
        #expect(text == " INFO Threshold XR removed the older part of this log.\n" + lines.suffix(10).joined() + "next run\n")
    }

    @Test func leavesOtherFilesAlone() throws {
        let home = try TemporaryDirectory()
        let real = try home.write("real", String(repeating: "x\n", count: 100))
        let link = home.url.appending(path: "link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        #expect(!MonadoServiceLog.shorten(link, maxBytes: 10, keptBytes: 5))
        #expect(!MonadoServiceLog.shorten(home.url, maxBytes: 10, keptBytes: 5))
        #expect(!MonadoServiceLog.shorten(home.url.appending(path: "missing"), maxBytes: 10, keptBytes: 5))
        #expect(try Data(contentsOf: real).count == 200)
    }

    @Test(arguments: [true, false]) func onlyWhileTheServiceIsStopped(running: Bool) async throws {
        let home = try TemporaryDirectory()
        let log = home.url.appending(path: "Library/Logs/Monado/monado-service.err.log")
        _ = try home.write("Library/Logs/Monado/monado-service.err.log", "")
        let handle = try FileHandle(forWritingTo: log)
        try handle.truncate(atOffset: UInt64(MonadoServiceLog.maxBytes + 1))
        _ = try await monadoStatus(in: home, running: running)
        #expect((try handle.seekToEnd() <= UInt64(MonadoServiceLog.keptBytes + 100)) == !running)
    }
}
