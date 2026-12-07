import Foundation
import Testing
@testable import ThresholdCore

struct VRCatalogueUpdateTests {
    static let builtInCommit = String(repeating: "a", count: 40)
    static let newCommit = String(repeating: "b", count: 40)

    static func catalogueJSON(games: Int, marker: String = "x") -> String {
        let list = (0..<games).map { #"{"id": "g\#($0)-\#(marker)", "name": "Game \#($0)", "editions": []}"# }
        return #"{"schema": "threshold-xr/vr-catalogue-1", "games": [\#(list.joined(separator: ","))], "implementations": []}"#
    }

    /// The Pages pointer and raw files, answered from memory.
    final class FakeGitHub: VRCatalogueUpdate.Fetching, @unchecked Sendable {
        var commit = VRCatalogueUpdateTests.newCommit
        var date = "2026-12-10T09:00:00Z"
        var catalogue = VRCatalogueUpdateTests.catalogueJSON(games: 150, marker: "new")
        /// What the pointer claims; nil to describe `catalogue` truthfully.
        var pointedSHA256: String?
        var catalogueSchema = "threshold-xr/vr-catalogue-1"
        var requested: [URL] = []

        func get(_ url: URL, accept: String) async throws -> Data {
            requested.append(url)
            if url == VRCatalogueUpdate.pointerURL {
                let data = Data(catalogue.utf8)
                let pointer: [String: Any] = [
                    "schema": "threshold-xr/vr-catalogue-pointer-1", "catalogue_schema": catalogueSchema,
                    "path": "catalogue/catalogue.json", "commit": commit, "date": date,
                    "sha256": pointedSHA256 ?? VRCatalogueUpdate.sha256(data), "bytes": data.count]
                return try JSONSerialization.data(withJSONObject: pointer)
            }
            #expect(url.absoluteString == "https://raw.githubusercontent.com/NikNakk/threshold-xr/\(commit)/catalogue/catalogue.json")
            return Data(catalogue.utf8)
        }
    }

    func setUp(version: String? = #"{"commit": "\#(builtInCommit)", "date": "2026-12-07T14:22:01Z"}"#) throws -> (TemporaryDirectory, Bundle) {
        let home = try TemporaryDirectory()
        try home.write("App.bundle/vr-catalogue.json", Self.catalogueJSON(games: 120, marker: "built-in"))
        if let version { try home.write("App.bundle/vr-catalogue-version.json", version) }
        return (home, try #require(Bundle(url: home.url.appending(path: "App.bundle"))))
    }

    @Test func usesTheBuiltInCatalogueUntilANewerOneIsDownloaded() async throws {
        let (home, bundle) = try setUp()
        let context = home.context()
        let builtIn = try #require(VRCatalogueUpdate.source(context: context, bundle: bundle))
        guard case .builtIn(_, let version) = builtIn else { Issue.record("expected the built-in copy"); return }
        #expect(version?.commit == Self.builtInCommit)
        #expect(VRCatalogueUpdate.isDue(context: context))

        let github = FakeGitHub()
        let outcome = try await VRCatalogueUpdate.check(context: context, bundle: bundle, fetcher: github)
        #expect(outcome == .updated(.init(commit: Self.newCommit, date: "2026-12-10T09:00:00Z")))
        let source = try #require(VRCatalogueUpdate.source(context: context, bundle: bundle))
        guard case .downloaded(let url, _) = source else { Issue.record("expected the download"); return }
        #expect(try VRCatalogue.load(url).games.first?.id == "g0-new")
        #expect(!VRCatalogueUpdate.isDue(context: context))

        // Checking again downloads nothing.
        github.requested = []
        #expect(try await VRCatalogueUpdate.check(context: context, bundle: bundle, fetcher: github) == .upToDate(.init(commit: Self.newCommit, date: "2026-12-10T09:00:00Z")))
        #expect(github.requested.count == 1)

        try VRCatalogueUpdate.useBuiltIn(context: context)
        guard case .builtIn = VRCatalogueUpdate.source(context: context, bundle: bundle) else { Issue.record("expected the built-in copy"); return }
    }

    @Test func anOlderCatalogueOnGitHubIsNotDownloaded() async throws {
        let (home, bundle) = try setUp()
        let github = FakeGitHub()
        github.date = "2026-12-01T00:00:00Z"
        let outcome = try await VRCatalogueUpdate.check(context: home.context(), bundle: bundle, fetcher: github)
        #expect(outcome == .upToDate(.init(commit: Self.builtInCommit, date: "2026-12-07T14:22:01Z")))
        #expect(github.requested == [VRCatalogueUpdate.pointerURL], "only the pointer was read")
    }

    @Test func aNewerAppCatalogueWinsOverAnOlderDownload() async throws {
        let (home, bundle) = try setUp()
        _ = try await VRCatalogueUpdate.check(context: home.context(), bundle: bundle, fetcher: FakeGitHub())
        // The app is updated with a catalogue from a later commit than the download.
        try home.write("App.bundle/vr-catalogue-version.json", #"{"commit": "\#(String(repeating: "c", count: 40))", "date": "2026-12-20T00:00:00Z"}"#)
        let newer = try #require(Bundle(url: home.url.appending(path: "App.bundle")))
        guard case .builtIn = VRCatalogueUpdate.source(context: home.context(), bundle: newer) else {
            Issue.record("expected the built-in copy"); return
        }
    }

    @Test func refusesBrokenTruncatedAndUnknownCatalogues() async throws {
        let (home, bundle) = try setUp()
        let context = home.context()
        for bad in ["not json", Self.catalogueJSON(games: 5),
                    Self.catalogueJSON(games: 150).replacingOccurrences(of: "vr-catalogue-1", with: "vr-catalogue-2")] {
            let github = FakeGitHub()
            github.catalogue = bad
            await #expect(throws: VRCatalogueUpdate.UpdateError.self) {
                try await VRCatalogueUpdate.check(context: context, bundle: bundle, fetcher: github)
            }
            guard case .builtIn = VRCatalogueUpdate.source(context: context, bundle: bundle) else {
                Issue.record("a bad download must leave the built-in copy in use"); return
            }
        }
        let github = FakeGitHub()
        github.commit = "../../evil"
        await #expect(throws: VRCatalogueUpdate.UpdateError.self) {
            try await VRCatalogueUpdate.check(context: context, bundle: bundle, fetcher: github)
        }
        #expect(github.requested == [VRCatalogueUpdate.pointerURL], "a malformed pointer leads nowhere")
    }

    @Test func aDownloadMustMatchThePublishedHash() async throws {
        let (home, bundle) = try setUp()
        let github = FakeGitHub()
        github.pointedSHA256 = String(repeating: "0", count: 64)
        await #expect(throws: VRCatalogueUpdate.UpdateError.self) {
            try await VRCatalogueUpdate.check(context: home.context(), bundle: bundle, fetcher: github)
        }
        guard case .builtIn = VRCatalogueUpdate.source(context: home.context(), bundle: bundle) else {
            Issue.record("a mismatched download must not be used"); return
        }
    }

    @Test func aCatalogueForANewerAppIsNotDownloaded() async throws {
        let (home, bundle) = try setUp()
        let github = FakeGitHub()
        github.catalogueSchema = "threshold-xr/vr-catalogue-2"
        let error = await #expect(throws: VRCatalogueUpdate.UpdateError.self) {
            try await VRCatalogueUpdate.check(context: home.context(), bundle: bundle, fetcher: github)
        }
        #expect(error?.errorDescription?.contains("newer version") == true)
        #expect(github.requested == [VRCatalogueUpdate.pointerURL])
    }

    @Test func neverReplacesAnOverrideOrADevelopersOwnCatalogue() async throws {
        let (home, bundle) = try setUp(version: "{}")
        await #expect(throws: VRCatalogueUpdate.UpdateError.self) {
            try await VRCatalogueUpdate.check(context: home.context(), bundle: bundle, fetcher: FakeGitHub())
        }
        let override = home.context(environment: ["THRESHOLD_VR_CATALOGUE": "~/mine.json"])
        #expect(VRCatalogueUpdate.source(context: override, bundle: bundle) == .override(home.url.appending(path: "mine.json")))
        await #expect(throws: VRCatalogueUpdate.UpdateError.self) {
            try await VRCatalogueUpdate.check(context: override, bundle: bundle, fetcher: FakeGitHub())
        }
    }

    @Test func onlyHTTPSIsFetched() async {
        await #expect(throws: VRCatalogueUpdate.UpdateError.self) {
            try await VRCatalogueUpdate.URLSessionFetcher().get(URL(string: "http://example.com/catalogue.json")!, accept: "*/*")
        }
    }
}
