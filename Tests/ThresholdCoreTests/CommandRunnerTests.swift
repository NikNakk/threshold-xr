import Foundation
import Testing
@testable import ThresholdCore

@Suite("Command runner")
struct CommandRunnerTests {
    @Test func keepsTheLastLinesOfShortCommands() async throws {
        let incomplete = try await withThrowingTaskGroup(of: Bool.self) { group in
            for _ in 0..<300 {
                group.addTask {
                    let result = try await ProcessCommandRunner().run("/bin/sh", arguments: [
                        "-c", "echo first; echo problem >&2; echo second",
                    ], timeout: 300)
                    return result.standardOutput != "first\nsecond\n" || result.standardError != "problem\n"
                }
            }
            return try await group.reduce(0) { $0 + ($1 ? 1 : 0) }
        }
        #expect(incomplete == 0)
    }
}
