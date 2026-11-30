import Foundation
import Testing
@testable import ThresholdCore

struct NotProtonGameSettingsTests {
    @Test func presetRoundTripUsesOnlyNotProtonSettings() throws {
        let home = try TemporaryDirectory()
        let support = "Library/Application Support/notproton/"
        try home.write(support + "tools", "notproton-fixture\t26.3.0\trosetta\tCrossOver\n")
        try home.write(support + "bridge/steam.exe", "Windows OpenVR runtime from VR_OVERRIDE: %s\nNOTPROTON_COMPANIONS")
        try home.write(support + "plugins/threshold-xr.conf", """
            [NOTPROTON_THRESHOLD_XR]
            [NOTPROTON_THRESHOLD_XR_OPENVR]
            [NOTPROTON_THRESHOLD_XR_VULKAN]
            [NOTPROTON_THRESHOLD_XR_OPENGL]
            [NOTPROTON_THRESHOLD_XR_FOVEATION]
            """)
        try home.write("Library/Application Support/Steam/compatibilitytools.d/notproton-fixture/run",
                       "# notproton-game-settings-1\nnp_feat_pick_variants()\nNOTPROTON_COMPANIONS", executable: true)
        let settings = NotProtonGameSettings(context: home.context())
        let preset = NotProtonGameSettings.Preset(graphics: .vulkan, openVR: true,
                                                  foveation: .performance, fixedCentre: true)
        try settings.save(preset, appID: 123)
        #expect(try settings.read(appID: 123) == preset)
        let output = try String(contentsOf: home.url.appending(path: support + "game-settings/123.conf"), encoding: .utf8)
        #expect(output.contains("CX_GRAPHICS_BACKEND=dxmt"))
        #expect(output.contains("NOTPROTON_RUNNER_VARIANT=threshold-xr-bridge+threshold-xr-dxmt+threshold-xr-vulkan"))
        #expect(output.contains("NOTPROTON_ENV_MWXR_GAZE_FOVEATION_PROFILE=0.25,10,22"))
        #expect(try settings.read(appID: 124) == nil)
        try settings.save(nil, appID: 123)
        #expect(try settings.read(appID: 123) == nil)
    }

    @Test func refusesForeignFilesAndUnsupportedRunners() throws {
        let home = try TemporaryDirectory()
        let settings = NotProtonGameSettings(context: home.context())
        let path = try home.write("Library/Application Support/notproton/game-settings/123.conf", "foreign data")
        #expect(throws: ReleaseError.self) { try settings.save(.init(), appID: 123) }
        #expect(try String(contentsOf: path, encoding: .utf8) == "foreign data")
        #expect(throws: ReleaseError.self) { try settings.save(.init(), appID: 124) }
    }
}
