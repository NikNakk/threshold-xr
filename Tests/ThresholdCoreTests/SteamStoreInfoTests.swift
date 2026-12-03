import Foundation
import Testing
@testable import ThresholdCore

struct SteamStoreInfoTests {
    @Test func parsesAndUnescapesShortDescription() {
        let json = #"{"620":{"success":true,"data":{"short_description":"  Portal&amp;&quot;2&quot; &#39;co-op&#39; "}}}"#
        #expect(SteamStoreInfo.parseShortDescription(Data(json.utf8), appID: 620) == #"Portal&"2" 'co-op'"#)
    }

    @Test func unlistedAppHasNoDescription() {
        let json = #"{"620":{"success":false}}"#
        #expect(SteamStoreInfo.parseShortDescription(Data(json.utf8), appID: 620) == nil)
        #expect(SteamStoreInfo.parseShortDescription(Data("{}".utf8), appID: 620) == nil)
    }

    @Test func prefersSteamsCachedHeader() throws {
        let home = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let context = DiscoveryContext(homeDirectory: home, userID: 501, environment: [:])
        #expect(!SteamStoreInfo.headerImage(appID: 620, context: context).isFileURL)
        let local = home.appending(path: "Library/Application Support/Steam/appcache/librarycache/620/header.jpg")
        try FileManager.default.createDirectory(at: local.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([0]).write(to: local)
        #expect(SteamStoreInfo.headerImage(appID: 620, context: context) == local)
    }
}
