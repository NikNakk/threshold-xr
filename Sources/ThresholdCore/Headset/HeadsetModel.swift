import Foundation

/// A headset Threshold XR knows: how to recognise it and what its owner can set up.
/// The Headset page shows only what the headset's model has, so a new headset is a new entry here.
public struct HeadsetModel: Sendable, Equatable, Identifiable {
    public enum Support: String, Sendable, Equatable {
        /// We have played games on it ourselves.
        case tested
        /// Monado has a driver, but we have not checked it enough to recommend it.
        case experimental
    }

    /// Something a headset may have. A setting that needs one is hidden without it.
    public enum Feature: String, Sendable, CaseIterable {
        case brightness, passthrough, playArea, eyeTracking
        /// A display connected to the Mac, whose refresh rate and colours the Mac sets.
        case display
        /// It plays over Wi-Fi.
        case wireless
        /// Controllers tracked by the headset's cameras, which need a calibration.
        case trackedControllers
    }

    public var id: String
    public var name: String
    public var support: Support
    public var usbVendorID: Int
    public var usbProductIDs: Set<Int>
    /// Refresh rates its display offers, in Hz.
    public var refreshRates: [Int]
    public var features: Set<Feature>
    /// How to connect it, for Set Up.
    public var connection: String
    /// What its owner should know doesn't work yet.
    public var limitation: String?
    /// What Monado calls it.
    public var monadoName: String
    /// Its display, where macOS may hide it.
    public var display: HeadsetDisplayOverride?
    /// Names its sound output may have, in lower case without spaces or punctuation.
    public var audioNames: [String] = []

    public func has(_ feature: Feature?) -> Bool { feature.map(features.contains) ?? true }

    /// The PS VR2's USB IDs are from Monado's psvr2 driver.
    public static let psvr2 = HeadsetModel(
        id: "psvr2", name: "PS VR2", support: .tested,
        usbVendorID: 0x054C, usbProductIDs: [0x0CDE], refreshRates: [90, 120],
        features: Set(Feature.allCases).subtracting([.wireless]), connection: "Connect the PS VR2 through its PC adapter",
        monadoName: "PS VR2 HMD", audioNames: ["psvr2", "playstationvr2"])

    /// Its display is 72 Hz, or 90 Hz where the Mac's connection has room for it. It tracks itself and its controllers.
    public static let picoNeo3Link = HeadsetModel(
        id: "pico-neo3-link", name: "Pico Neo 3 Link", support: .experimental,
        usbVendorID: 0x2D40, usbProductIDs: [0x0016], refreshRates: [72, 90],
        features: [.display], connection: "Connect the Pico Neo 3 Link with its DisplayPort cable and switch it to DisplayPort mode",
        monadoName: "Pico Neo 3 Link", audioNames: ["piconeo3"])

    public static let riftS = HeadsetModel(
        id: "rift-s", name: "Oculus Rift S", support: .experimental,
        usbVendorID: 0x2833, usbProductIDs: [0x0051], refreshRates: [80],
        features: [.display], connection: "Connect the Oculus Rift S by DisplayPort and USB",
        limitation: "Your Mac asks whether Monado may use the camera: the Rift S finds your head and controllers with its own. If you don't allow it, games can tell which way they point, but not where they are.",
        monadoName: "Oculus Rift S", display: HeadsetDisplayOverride(vendorID: 0x3ED2, productID: 0x0012), audioNames: ["rifts"])

    /// Any headset that runs ALVR, such as a Pico Neo 3 or a Quest. Nothing about it is on USB, so it isn't one of `known`.
    public static let wireless = HeadsetModel(
        id: "alvr", name: "Wireless headset", support: .experimental,
        usbVendorID: 0, usbProductIDs: [], refreshRates: [72, 80, 90, 120],
        features: [.wireless], connection: "Open ALVR on your headset",
        limitation: "Sound comes from your Mac: it can't be sent to the headset yet.",
        monadoName: "ALVR headset")

    /// The headsets that can be recognised on USB.
    public static let known: [HeadsetModel] = [.psvr2, .picoNeo3Link, .riftS]

    /// The headset to describe when none is connected.
    public static let assumed: HeadsetModel = .psvr2

    /// The model Monado is running, by the name it gives the head device.
    public static func running(_ monadoName: String) -> HeadsetModel? {
        (known + [.wireless]).first { $0.monadoName == monadoName }
    }

    public static func matching(_ device: USBDeviceInfo) -> HeadsetModel? {
        known.first { $0.usbVendorID == device.vendorID && $0.usbProductIDs.contains(device.productID) }
    }
}
