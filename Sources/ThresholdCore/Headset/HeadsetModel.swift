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

    public func has(_ feature: Feature?) -> Bool { feature.map(features.contains) ?? true }

    /// USB IDs are from Monado's psvr2 driver.
    public static let psvr2 = HeadsetModel(
        id: "psvr2", name: "PS VR2", support: .tested,
        usbVendorID: 0x054C, usbProductIDs: [0x0CDE], refreshRates: [90, 120],
        features: Set(Feature.allCases), connection: "Connect the PS VR2 through its PC adapter")

    public static let known: [HeadsetModel] = [.psvr2]

    /// The headset to describe when none is connected.
    public static let assumed: HeadsetModel = .psvr2

    public static func matching(_ device: USBDeviceInfo) -> HeadsetModel? {
        known.first { $0.usbVendorID == device.vendorID && $0.usbProductIDs.contains(device.productID) }
    }
}
