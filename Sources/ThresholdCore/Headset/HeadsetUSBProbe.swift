import Foundation
import IOKit
import IOKit.usb

/// A USB device seen in the IOKit registry.
public struct USBDeviceInfo: Sendable, Hashable {
    public var vendorID: Int
    public var productID: Int
    public var productName: String?
    public var locationID: Int?

    public init(vendorID: Int, productID: Int, productName: String? = nil, locationID: Int? = nil) {
        self.vendorID = vendorID
        self.productID = productID
        self.productName = productName
        self.locationID = locationID
    }
}

/// What USB tells us about the headset, without opening any device.
public struct HeadsetUSBState: Sendable, Equatable {
    public var headset: USBDeviceInfo?
    /// Which known headset `headset` is.
    public var model: HeadsetModel?
    /// Other devices from the headset makers (adapters, controllers) that may help diagnose
    /// a headset that is plugged in but not powered.
    public var otherDevices: [USBDeviceInfo]

    public init(headset: USBDeviceInfo? = nil, model: HeadsetModel? = nil, otherDevices: [USBDeviceInfo] = []) {
        self.headset = headset
        self.model = model
        self.otherDevices = otherDevices
    }

    public init(devices: [USBDeviceInfo]) {
        let vendors = Set(HeadsetModel.known.map(\.usbVendorID))
        let found = devices.lazy.compactMap { device in HeadsetModel.matching(device).map { (device, $0) } }.first
        self.init(headset: found?.0, model: found?.1,
                  otherDevices: devices.filter { vendors.contains($0.vendorID) && HeadsetModel.matching($0) == nil })
    }

    /// Asks `usb` about each known headset maker.
    public static func read(_ usb: any USBDeviceEnumerating) -> HeadsetUSBState {
        HeadsetUSBState(devices: Set(HeadsetModel.known.map(\.usbVendorID)).sorted().flatMap(usb.devices(vendorID:)))
    }

    public var headsetPresent: Bool { headset != nil }
}

public protocol USBDeviceEnumerating: Sendable {
    func devices(vendorID: Int) -> [USBDeviceInfo]
}

/// Reads the IOKit USB registry. Passive: it does not open or claim devices,
/// so it is safe while Monado owns the headset.
public struct IOKitUSBEnumerator: USBDeviceEnumerating {
    public init() {}

    public func devices(vendorID: Int) -> [USBDeviceInfo] {
        // Match every USB device and filter here: adding idVendor to the
        // matching dictionary silently matched nothing on macOS 27.
        guard let matching = IOServiceMatching("IOUSBHostDevice") else { return [] }
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(iterator) }

        var result: [USBDeviceInfo] = []
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            func property(_ key: String) -> Any? {
                IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
            }
            guard let vendor = (property(kUSBVendorID) as? NSNumber)?.intValue, vendor == vendorID else { continue }
            let product = (property(kUSBProductID) as? NSNumber)?.intValue ?? 0
            var name = property(kUSBProductString) as? String ?? property("USB Product Name") as? String
            if name?.isEmpty == true { name = nil }
            let location = (property(kUSBDevicePropertyLocationID) as? NSNumber)?.intValue
            result.append(USBDeviceInfo(vendorID: vendor, productID: product, productName: name, locationID: location))
        }
        return result
    }
}
