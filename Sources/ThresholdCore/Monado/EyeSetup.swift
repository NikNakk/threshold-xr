import Foundation

public enum EyeSetupMode: String, Sendable {
    case ipd
    case ipdLive = "ipd-live"
    case calibrate
    case verify
}

public struct EyeCentringOffset: Decodable, Sendable, Equatable {
    public let xMM: Double
    public let yMM: Double

    public var withinTarget: Bool { abs(xMM) <= 2 && abs(yMM) <= 2 }

    enum CodingKeys: String, CodingKey {
        case xMM = "x_mm"
        case yMM = "y_mm"
    }
}

public struct EyeSetupStatus: Decodable, Sendable {
    public enum Phase: String, Decodable, Sendable {
        case waiting, ipd, tracking, ready, sampling, `repeat`, retry, review, verify, saved, done, cancelled
        case ipdCapture = "ipd_capture"
        case ipdHeld = "ipd_held"
        case ipdLive = "ipd_live"
        case ipdRange = "ipd_range"
    }

    public let phase: Phase
    public let lensMM: Double
    public let completedTargets: Int
    public let targetCount: Int
    public let fitRMSDegrees: Double
    public let centringAvailable: Bool?
    public let leftCentring: EyeCentringOffset?
    public let rightCentring: EyeCentringOffset?
    public let lensTarget: Int?
    public let lensTargetCount: Int?
    public let lensCaptureRetry: Bool?

    enum CodingKeys: String, CodingKey {
        case phase = "eye_setup"
        case lensMM = "lens_mm"
        case completedTargets = "completed_targets"
        case targetCount = "target_count"
        case fitRMSDegrees = "fit_rms_deg"
        case centringAvailable = "centring_available"
        case leftCentring = "left_centring"
        case rightCentring = "right_centring"
        case lensTarget = "lens_target"
        case lensTargetCount = "lens_target_count"
        case lensCaptureRetry = "lens_capture_retry"
    }
}

public enum EyeSetup {
    private static let gazeOverrides = [
        "PSVR2_GAZE_YAW_GAIN", "PSVR2_GAZE_YAW_OFFSET_DEG",
        "PSVR2_GAZE_PITCH_GAIN", "PSVR2_GAZE_PITCH_OFFSET_DEG",
    ]

    public static func executable(in installation: MonadoInstallation) -> URL? {
        guard let executable = installation.tools["psvr2-openxr-test"],
              !FileProbe.containsEmbeddedStrings(["--eye-setup"], in: executable).isEmpty else {
            return nil
        }
        return executable
    }

    public static func supportsLiveGazeFit(_ executable: URL) -> Bool {
        FileProbe.containsEmbeddedStrings(["ipd-live"], in: executable).contains("ipd-live")
    }

    public static func unavailableReason(for mode: EyeSetupMode, installation: MonadoInstallation) -> String? {
        guard installation.runtimeManifest?.libraryExists == true else {
            return "The selected Monado installation has no usable OpenXR runtime manifest."
        }
        guard mode != .ipd else { return nil }
        let environment = installation.agent?.environment ?? [:]
        if let streams = environment["PSVR2_GAZE_STREAMS"]?.lowercased(),
           ["0", "no", "n", "false", "off"].contains(streams) {
            return "Eye tracking is disabled in the Monado service environment."
        }
        if mode == .calibrate && gazeOverrides.contains(where: { !(environment[$0] ?? "").isEmpty }) {
            return "Clear the Monado gaze gain and offset overrides and reload the service before calibrating."
        }
        return nil
    }

    public static func environment(for installation: MonadoInstallation) -> [String: String] {
        var environment = PlayAreaCalibration.ipcEnvironment(from: installation)
        environment["XR_RUNTIME_JSON"] = installation.runtimeManifest?.url.path
        return environment
    }

    public static func calibrationURL(context: DiscoveryContext) -> URL {
        context.home("Library/Application Support/monado/psvr2/gaze_user_calibration.txt")
    }
}
