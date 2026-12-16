import Foundation
import Testing
@testable import ThresholdCore

@Suite("PS VR2 eye setup")
struct EyeSetupTests {
    @Test func discoversGuidedHelperAndUsesItsOwnRuntime() throws {
        let home = try TemporaryDirectory()
        _ = try makeMonadoInstall(in: home, environment: [
            "XDG_RUNTIME_DIR": "/fixture/monado",
            "PSVR2_GAZE_YAW_GAIN": "1.1",
        ])
        let relative = ".local/monado-test/bin/psvr2-openxr-test"
        try home.write(relative, "--gaze-calibrate\n", executable: true)
        #expect(EyeSetup.executable(in: MonadoInstallation.discover(context: home.context())) == nil)

        let helper = try home.write(relative, "--gaze-calibrate\n--eye-setup\n", executable: true)
        let installation = MonadoInstallation.discover(context: home.context())
        #expect(EyeSetup.executable(in: installation) == helper)
        let environment = EyeSetup.environment(for: installation)
        #expect(environment["XR_RUNTIME_JSON"] == installation.runtimeManifest?.url.path)
        #expect(environment["XDG_RUNTIME_DIR"] == "/fixture/monado")
        #expect(EyeSetup.unavailableReason(for: .ipd, installation: installation) == nil)
        #expect(EyeSetup.unavailableReason(for: .verify, installation: installation) == nil)
        #expect(EyeSetup.unavailableReason(for: .calibrate, installation: installation) != nil)
    }

    @Test func distinguishesHeldReadingsFromLiveAndTargetCapture() throws {
        let decoder = JSONDecoder()
        let phases: [(String, EyeSetupStatus.Phase)] = [
            ("ipd_held", .ipdHeld), ("ipd_live", .ipdLive), ("ipd_range", .ipdRange), ("ipd_capture", .ipdCapture),
        ]
        for (phase, expected) in phases {
            let data = Data("""
            {"eye_setup":"\(phase)","lens_mm":64,"completed_targets":0,"target_count":9,
             "fit_rms_deg":0,"lens_target":3,"lens_target_count":5,"lens_capture_retry":false}
            """.utf8)
            let status = try decoder.decode(EyeSetupStatus.self, from: data)
            #expect(status.phase == expected)
            #expect(status.lensTarget == 3)
            #expect(status.lensTargetCount == 5)
        }
    }

    @Test func readsIndependentCentringSamplesAndMissingEye() throws {
        let update = try JSONDecoder().decode(
            EyeSetupStatus.self,
            from: Data("""
            {"eye_setup":"ipd","lens_mm":64,"completed_targets":0,"target_count":9,"fit_rms_deg":0,
             "centring_available":true,"left_centring":{"x_mm":-1.0,"y_mm":2.0},"right_centring":null}
            """.utf8)
        )
        #expect(update.centringAvailable == true)
        #expect(update.leftCentring?.withinTarget == true)
        #expect(update.leftCentring?.xMM == -1.0)
        #expect(update.rightCentring == nil)
        let offCentre = try JSONDecoder().decode(EyeCentringOffset.self, from: Data(#"{"x_mm":0,"y_mm":-2.1}"#.utf8))
        #expect(!offCentre.withinTarget)
    }

    @Test func readsHelperProgressAndTerminalOutcome() throws {
        let decoder = JSONDecoder()
        let progress = try decoder.decode(
            EyeSetupStatus.self,
            from: Data(#"{"eye_setup":"repeat","lens_mm":64,"completed_targets":3,"target_count":9,"fit_rms_deg":0}"#.utf8)
        )
        #expect(progress.phase == .repeat)
        #expect(progress.lensMM == 64)
        #expect(progress.completedTargets == 3)
        #expect(progress.targetCount == 9)

        let result = try decoder.decode(
            EyeSetupStatus.self,
            from: Data(#"{"eye_setup":"saved","lens_mm":64,"completed_targets":9,"target_count":9,"fit_rms_deg":1.2}"#.utf8)
        )
        #expect(result.phase == .saved)
        #expect(result.fitRMSDegrees == 1.2)
        #expect(throws: DecodingError.self) {
            try decoder.decode(EyeSetupStatus.self, from: Data(#"{"confirmed":true}"#.utf8))
        }
    }
}
