import XCTest
@testable import ThresholdCore

private struct StackDownloader: ReleaseDownloading {
    var responses: [String: Data]
    func download(_ url: URL, to destination: URL, maximumSize: Int64) async throws {
        guard let data = responses[url.absoluteString], data.count <= maximumSize else {
            throw ReleaseError.invalid("Network fixture unavailable")
        }
        try data.write(to: destination)
    }
}

final class StackReleaseCatalogueTests: XCTestCase {
    private let listing = "https://api.github.com/repos/NikNakk/threshold-xr/releases?per_page=30"

    private func stack(_ id: String, channel: String, evidence: String? = "PS VR2, Alyx, 30 minutes") throws -> Data {
        var stack = ReleaseStack(schema: "threshold-xr/stack-1", id: id, channel: channel, releases: [
            .init(component: "monado", repository: "NikNakk/monado", tag: "threshold-v1",
                  manifestSHA256: String(repeating: "a", count: 64)),
        ])
        if let evidence { stack.verified = .init(evidence: evidence, date: "2026-12-06") }
        return try JSONEncoder().encode(stack)
    }

    private func release(_ tag: String, _ data: Data, published: String, prerelease: Bool = false,
                         draft: Bool = false, digest: String? = nil) -> [String: Any] {
        ["tag_name": tag, "draft": draft, "prerelease": prerelease, "published_at": published, "assets": [
            ["name": "threshold-stack.json", "size": data.count, "state": "uploaded",
             "digest": digest ?? "sha256:" + ReleaseRepository.digest(data)],
        ]]
    }

    private func catalogue(_ releases: [[String: Any]], files: [String: Data]) throws -> StackReleaseCatalogue {
        var responses = files.reduce(into: [String: Data]()) {
            $0[StackReleaseCatalogue.assetURL(tag: $1.key).absoluteString] = $1.value
        }
        responses[listing] = try JSONSerialization.data(withJSONObject: releases)
        return StackReleaseCatalogue(downloader: StackDownloader(responses: responses))
    }

    func testTagFormat() {
        XCTAssertTrue(StackReleaseCatalogue.isStackTag("stack-stable-20261206", channel: .stable))
        XCTAssertTrue(StackReleaseCatalogue.isStackTag("stack-stable-20261206-2", channel: .stable))
        XCTAssertFalse(StackReleaseCatalogue.isStackTag("stack-stable-20261206", channel: .experimental))
        XCTAssertFalse(StackReleaseCatalogue.isStackTag("stack-stable-2026120", channel: .stable))
        XCTAssertFalse(StackReleaseCatalogue.isStackTag("stack-stable-20261206-", channel: .stable))
        XCTAssertFalse(StackReleaseCatalogue.isStackTag("stack-stable-20261206-2-3", channel: .stable))
        XCTAssertFalse(StackReleaseCatalogue.isStackTag("threshold-v1", channel: .stable))
    }

    func testFindsNewestStableAndIgnoresDraftsPrereleasesAndOtherChannels() async throws {
        let older = try stack("stack-stable-20261201", channel: "stable")
        let newer = try stack("stack-stable-20261206", channel: "stable")
        let experimental = try stack("stack-experimental-20261207", channel: "experimental", evidence: nil)
        let catalogue = try catalogue([
            release("stack-stable-20261201", older, published: "2026-12-01T10:00:00Z"),
            release("stack-stable-20261206", newer, published: "2026-12-06T10:00:00Z"),
            release("stack-stable-20261208", newer, published: "2026-12-08T10:00:00Z", draft: true),
            release("stack-stable-20261209", newer, published: "2026-12-09T10:00:00Z", prerelease: true),
            release("stack-experimental-20261207", experimental, published: "2026-12-07T10:00:00Z", prerelease: true),
        ], files: ["stack-stable-20261201": older, "stack-stable-20261206": newer,
                   "stack-experimental-20261207": experimental])
        let stable = await catalogue.latest(.stable)
        XCTAssertEqual(stable.stack?.id, "stack-stable-20261206")
        XCTAssertNil(stable.error)
        let latest = await catalogue.latest(.experimental)
        XCTAssertEqual(latest.stack?.id, "stack-experimental-20261207")
    }

    func testStableNeedsEvidenceAndMatchingIdentity() async throws {
        let good = try stack("stack-stable-20261201", channel: "stable")
        let noEvidence = try stack("stack-stable-20261206", channel: "stable", evidence: " ")
        let wrongID = try stack("stack-stable-20261201", channel: "stable")
        let catalogue = try catalogue([
            release("stack-stable-20261201", good, published: "2026-12-01T10:00:00Z"),
            release("stack-stable-20261206", noEvidence, published: "2026-12-06T10:00:00Z"),
            release("stack-stable-20261207", wrongID, published: "2026-12-07T10:00:00Z"),
        ], files: ["stack-stable-20261201": good, "stack-stable-20261206": noEvidence, "stack-stable-20261207": wrongID])
        let result = await catalogue.latest(.stable)
        XCTAssertEqual(result.stack?.id, "stack-stable-20261201")
        XCTAssertNotNil(result.error, "skipped newer releases are reported")
    }

    func testWindowsCompatibilityDecodesAndValidates() throws {
        let json = Data("""
            {"schema": "threshold-xr/stack-1", "id": "stack-stable-20261206", "channel": "stable",
             "releases": [{"component": "monado", "repository": "NikNakk/monado", "tag": "threshold-v1",
                           "manifest_sha256": "\(String(repeating: "a", count: 64))"}],
             "windows": {"minimum": {"crossover": "26.3.0.39832", "notproton": "1.2.8"},
                         "tested": [{"runner": "crossover", "version": "26.3.0.39832", "notproton": "1.2.9"},
                                    {"runner": "wine", "version": "11.0"}]}}
            """.utf8)
        var stack = try JSONDecoder().decode(ReleaseStack.self, from: json)
        XCTAssertNoThrow(try stack.validate())
        XCTAssertEqual(stack.windows?.minimum.notproton, "1.2.8")
        stack.windows?.tested.append(.init(runner: "wine", version: "11.0", notproton: "1.2.9"))
        XCTAssertThrowsError(try stack.validate(), "only CrossOver entries name a NotProton version")
        stack.windows?.tested = [.init(runner: "proton", version: "9.0", notproton: nil)]
        XCTAssertThrowsError(try stack.validate())
    }

    func testRejectsAssetThatDiffersFromTheRelease() async throws {
        let data = try stack("stack-stable-20261206", channel: "stable")
        let catalogue = try catalogue([
            release("stack-stable-20261206", data, published: "2026-12-06T10:00:00Z",
                    digest: "sha256:" + String(repeating: "0", count: 64)),
        ], files: ["stack-stable-20261206": data])
        let result = await catalogue.latest(.stable)
        XCTAssertNil(result.stack)
        XCTAssertNotNil(result.error)
    }
}
