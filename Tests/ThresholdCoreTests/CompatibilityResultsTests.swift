import Foundation
import Testing
@testable import ThresholdCore

struct CompatibilityResultsTests {
    func record(_ status: VRCatalogue.Status, route: String = "notproton", date: String,
                implementation: String = "half-life-2/sourcevr") -> CompatibilityRecord {
        CompatibilityRecord(
            id: CompatibilityRecord.makeID(date: date, route: route, implementation: implementation),
            game: "half-life-2", implementation: implementation, status: status, recorded: date, observed: date,
            route: route, evidence: [.init(kind: "report", ref: "Threshold XR app")])
    }

    @Test func idsFollowTheCatalogueStyle() {
        #expect(CompatibilityRecord.makeID(date: "2026-12-07", route: "notproton", implementation: "black-mesa/black-mesa-vr-macos")
                == "2026-12-07-notproton-black-mesa-vr-macos")
        #expect(CompatibilityRecord.makeID(date: "2026-12-07", route: "wine", implementation: "pcvr-mods-hub:CP_VRPort")
                == "2026-12-07-wine-pcvr-mods-hub-cp-vrport")
    }

    @Test func savesInTheCatalogueFormatAndReadsItBack() throws {
        let home = try TemporaryDirectory()
        let context = home.context()
        var saved = record(.playable, date: "2026-12-07")
        saved.environment = .init(thresholdXR: .init(version: "1.0"), headset: .init(model: "Vision Pro"),
                                  foveation: .init(mode: "eye-tracked"))
        saved.issues = [.init(summary: "Menus flicker")]
        try CompatibilityResults.save(saved, context: context)
        let url = CompatibilityResults.url(for: saved, context: context)
        #expect(url.path.hasSuffix("Threshold XR/VR Catalogue/Results/half-life-2/2026-12-07-notproton-sourcevr.json"))
        let json = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        #expect(json["schema"] as? String == "threshold-xr/vr-compatibility-1")
        #expect(json["status"] as? String == "playable")
        #expect(json["basis"] as? String == "observed")
        #expect(json["notes"] == nil, "empty fields are left out")
        #expect((json["environment"] as? [String: Any])?["threshold_xr"] != nil)

        try home.write("Library/Application Support/Threshold XR/VR Catalogue/Results/half-life-2/junk.json", "{}")
        try home.write("Library/Application Support/Threshold XR/VR Catalogue/Results/other-game/\(saved.id).json",
                       String(decoding: try CompatibilityResults.encode(saved), as: UTF8.self))
        #expect(CompatibilityResults.load(context: context) == [saved], "files that are not records, or are misfiled, are skipped")

        try CompatibilityResults.delete(saved, context: context)
        #expect(CompatibilityResults.load(context: context).isEmpty)
    }

    @Test func localResultsShowOnTheCatalogue() throws {
        let catalogue = try VRCatalogueTests().catalogue()
        let merged = catalogue.applying(localResults: [
            record(.vrFunctional, date: "2026-12-01"),
            record(.playable, date: "2026-12-05"),
            record(.launches, route: "android-guest", date: "2026-12-06"),
        ])
        let sourceVR = try #require(merged.implementations.first { $0.id == "half-life-2/sourcevr" })
        let byRoute = Dictionary(uniqueKeysWithValues: (sourceVR.txr ?? []).map { ($0.route, $0) })
        #expect(byRoute["notproton"]?.status == .playable, "the latest run on a route wins")
        #expect(byRoute["notproton"]?.isLocal == true)
        #expect(byRoute["notproton"]?.regression == nil)
        #expect(byRoute["android-guest"]?.status == .launches)
        #expect(byRoute["android-guest"]?.regression == true, "lower than the catalogue's earlier result")
        #expect(byRoute["linux-guest"]?.isLocal == false, "other routes keep the catalogue's result")
        #expect(sourceVR.hasLocalResult)
    }

    @Test func anOlderLocalRunDoesNotReplaceANewerCatalogueResult() throws {
        let merged = try VRCatalogueTests().catalogue().applying(localResults: [record(.blocked, route: "android-guest", date: "2026-10-01")])
        let result = merged.implementations.first { $0.id == "half-life-2/sourcevr" }?.txr?.first { $0.route == "android-guest" }
        #expect(result?.status == .playable)
        #expect(result?.isLocal == false)
    }

    @Test func resultsAlreadyInTheCatalogueCountOnce() throws {
        var catalogue = try VRCatalogueTests().catalogue()
        let local = record(.playable, route: "wine", date: "2026-12-07")
        catalogue.compatibility = [.init(game: "half-life-2", id: local.id)]
        #expect(catalogue.applying(localResults: [local]).implementations.allSatisfy { !$0.hasLocalResult })
    }
}
