import Foundation
import Testing
@testable import ThresholdCore

struct HeadsetDisplayOverrideTests {
    private func run(_ script: String) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", script]
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
    }

    private func plist(_ file: URL) throws -> [String: Any] {
        try #require(try PropertyListSerialization.propertyList(from: Data(contentsOf: file), format: nil) as? [String: Any])
    }

    @Test func showsAHiddenDisplayAndHidesItAgain() throws {
        let home = try TemporaryDirectory()
        let apple = home.url.appending(path: "Apple's"), local = home.url.appending(path: "local folder")
        let display = try #require(HeadsetModel.riftS.display)
        #expect(display.file(in: apple).path.hasSuffix("/DisplayVendorID-3ed2/DisplayProductID-12"))
        #expect(!display.isHidden(apple: apple, local: local), "a Mac that doesn't know the display shows it")

        let original = ["is-hmd": true, "edid-patches": [["offset": 8]]] as [String: Any]
        let source = display.file(in: apple)
        try FileManager.default.createDirectory(at: source.deletingLastPathComponent(), withIntermediateDirectories: true)
        try PropertyListSerialization.data(fromPropertyList: original, format: .xml, options: 0).write(to: source)
        #expect(display.isHidden(apple: apple, local: local))

        try run(display.showScript(apple: apple, local: local))
        try run(display.showScript(apple: apple, local: local))
        #expect(!display.isHidden(apple: apple, local: local) && display.isLifted(local: local))
        let lifted = try plist(display.file(in: local))
        #expect(lifted["DisplayVendorID"] as? Int == 0x3ED2 && lifted["DisplayProductID"] as? Int == 0x12)
        #expect(lifted["edid-patches"] != nil, "the rest of Apple's settings stay")
        let folder = display.file(in: local).deletingLastPathComponent()
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["DisplayProductID-12"])

        try run(display.hideScript(local: local))
        #expect(display.isHidden(apple: apple, local: local) && !display.isLifted(local: local))
    }

    @Test func showsADisplayWithoutAnAppleOverride() throws {
        let home = try TemporaryDirectory()
        let display = HeadsetDisplayOverride(vendorID: 0x1234, productID: 0xAB)
        try run(display.showScript(apple: home.url.appending(path: "none"), local: home.url))
        #expect(display.isLifted(local: home.url))
    }
}
