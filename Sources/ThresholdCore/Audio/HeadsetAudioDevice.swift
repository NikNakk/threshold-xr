import CoreAudio
import Foundation

public struct HeadsetAudioLevel: Codable, Equatable, Sendable {
    public var volume: Float {
        didSet { volume = Self.normalized(volume) }
    }
    public var muted: Bool

    public init(volume: Float = 1, muted: Bool = false) {
        self.volume = Self.normalized(volume)
        self.muted = muted
    }

    private static func normalized(_ volume: Float) -> Float {
        volume.isFinite ? min(max(volume, 0), 1) : 1
    }
}

public struct HeadsetAudioDevice: Identifiable, Equatable, Sendable {
    public var id: String { uid }
    public let uid: String
    public let name: String
    public let manufacturer: String
    public let transport: String
    public let sampleRate: Double
    public let outputChannels: Int
    public let inputChannels: Int
    public let outputStreams: Int
    public let streamFormats: [String]
    public let bufferFrames: UInt32?
    public let nativeVolume: Bool
    public let nativeMute: Bool
    public let canBeDefault: Bool
    public let softwareAvailable: Bool

    /// Only suggest a known headset name when there is one unambiguous match.
    /// Other headsets, or duplicate names, are paired explicitly using their UID.
    public static func suggestedUID(in devices: [Self]) -> String? {
        let matches = devices.filter {
            let name = $0.name.lowercased().filter { $0.isLetter || $0.isNumber }
            return HeadsetModel.known.contains { $0.audioNames.contains(where: name.contains) }
        }
        return matches.count == 1 ? matches[0].uid : nil
    }
}

enum HeadsetAudioError: LocalizedError {
    case hal(String, OSStatus)
    case unavailable(String)

    var errorDescription: String? {
        switch self {
        case let .hal(action, status):
            let code = UInt32(bitPattern: status).bigEndian
            let fourCC = withUnsafeBytes(of: code) { bytes -> String? in
                guard bytes.allSatisfy({ (32...126).contains($0) }) else { return nil }
                return String(bytes: bytes, encoding: .ascii)
            }
            return "\(action) failed (Core Audio \(fourCC.map { "'\($0)' / " } ?? "")\(status))."
        case let .unavailable(message):
            return message
        }
    }
}

enum HeadsetHAL {
    static let system = AudioObjectID(kAudioObjectSystemObject)
    static let output = kAudioObjectPropertyScopeOutput
    static let input = kAudioObjectPropertyScopeInput

    static func address(_ selector: AudioObjectPropertySelector,
                        _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                        _ element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain)
        -> AudioObjectPropertyAddress {
        .init(mSelector: selector, mScope: scope, mElement: element)
    }

    static func check(_ status: OSStatus, _ action: String) throws {
        guard status == noErr else { throw HeadsetAudioError.hal(action, status) }
    }

    static func property<T>(_ object: AudioObjectID, _ property: AudioObjectPropertyAddress,
                            _ initial: T) -> T? {
        var property = property
        var value = initial
        var size = UInt32(MemoryLayout<T>.size)
        let result = withUnsafeMutablePointer(to: &value) {
            AudioObjectGetPropertyData(object, &property, 0, nil, &size, UnsafeMutableRawPointer($0))
        }
        return result == noErr && size == MemoryLayout<T>.size ? value : nil
    }

    static func string(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        guard let value = property(object, address(selector), nil as CFString?), let value else { return nil }
        return value as String
    }

    static func ids(_ object: AudioObjectID, _ property: AudioObjectPropertyAddress) -> [AudioObjectID]? {
        var property = property
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(object, &property, 0, nil, &size) == noErr else { return nil }
        let stride = MemoryLayout<AudioObjectID>.stride
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / stride)
        guard !ids.isEmpty else { return [] }
        let result = ids.withUnsafeMutableBytes {
            AudioObjectGetPropertyData(object, &property, 0, nil, &size, $0.baseAddress!)
        }
        guard result == noErr, Int(size) / stride <= ids.count else { return nil }
        return Array(ids.prefix(Int(size) / stride))
    }

    static func channels(_ device: AudioDeviceID, _ scope: AudioObjectPropertyScope) -> Int? {
        var property = address(kAudioDevicePropertyStreamConfiguration, scope)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device, &property, 0, nil, &size) == noErr else { return nil }
        if size == 0 { return 0 }
        let list = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { list.deallocate() }
        guard AudioObjectGetPropertyData(device, &property, 0, nil, &size, list) == noErr else { return nil }
        let buffers = UnsafeMutableAudioBufferListPointer(list.assumingMemoryBound(to: AudioBufferList.self))
        return buffers.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    static func write<T>(_ object: AudioObjectID, _ property: AudioObjectPropertyAddress,
                         _ value: T, _ action: String) throws {
        var property = property
        var value = value
        try withUnsafePointer(to: &value) {
            try check(AudioObjectSetPropertyData(object, &property, 0, nil, UInt32(MemoryLayout<T>.size), $0), action)
        }
    }

    static var defaultOutput: AudioDeviceID? {
        property(system, address(kAudioHardwarePropertyDefaultOutputDevice), AudioDeviceID(0)).flatMap { $0 == 0 ? nil : $0 }
    }

    static func setDefault(_ endpoint: Endpoint) throws {
        guard string(endpoint.object, kAudioDevicePropertyDeviceUID) == endpoint.info.uid else {
            throw HeadsetAudioError.unavailable("The audio output disappeared before it could be selected.")
        }
        try write(system, address(kAudioHardwarePropertyDefaultOutputDevice), endpoint.object, "Changing the default output")
    }

    static func format(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> AudioStreamBasicDescription? {
        property(object, address(selector), AudioStreamBasicDescription())
    }

    static func formatDescription(_ format: AudioStreamBasicDescription) -> String {
        let layout = format.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0 ? "planar" : "interleaved"
        let content = isFloatPCM(format) ? "Float32 PCM" : String(format: "0x%08X", format.mFormatID)
        return "\(content), \(format.mSampleRate) Hz, \(format.mChannelsPerFrame) ch, \(layout)"
    }

    static func isFloatPCM(_ format: AudioStreamBasicDescription) -> Bool {
        let flags = format.mFormatFlags
        let packedFloat = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked
        let bufferChannels = flags & kAudioFormatFlagIsNonInterleaved != 0 ? 1 : format.mChannelsPerFrame
        return format.mFormatID == kAudioFormatLinearPCM && flags & packedFloat == packedFloat
            && flags & kAudioFormatFlagIsBigEndian == kAudioFormatFlagsNativeEndian
            && format.mBitsPerChannel == 32 && format.mChannelsPerFrame > 0
            && format.mBytesPerFrame == bufferChannels * 4 && format.mFramesPerPacket == 1
    }

    struct Control<T> where T: Sendable {
        let addresses: [AudioObjectPropertyAddress]
        let initial: T

        func values(_ device: AudioObjectID) -> [T]? {
            let results = addresses.compactMap { HeadsetHAL.property(device, $0, initial) }
            return results.count == addresses.count ? results : nil
        }

        func write(_ device: AudioObjectID, _ values: [T], replacing previous: [T], _ action: String) throws {
            for (index, address) in addresses.enumerated() {
                do { try HeadsetHAL.write(device, address, values[index], action) }
                catch {
                    for applied in 0..<index {
                        try? HeadsetHAL.write(device, addresses[applied], previous[applied], action)
                    }
                    throw error
                }
            }
        }
    }

    struct Endpoint {
        let info: HeadsetAudioDevice
        let object: AudioDeviceID
        let streams: [AudioStreamID]
        let volume: Control<Float>?
        let mute: Control<UInt32>?

        func nativeLevel() -> HeadsetAudioLevel {
            HeadsetAudioLevel(volume: volume?.values(object)?.max() ?? 1,
                              muted: mute?.values(object)?.allSatisfy { $0 != 0 } ?? false)
        }

        func setVolume(_ target: Float) throws {
            guard let volume, let old = volume.values(object) else {
                throw HeadsetAudioError.unavailable("The headset’s native volume control is unavailable.")
            }
            let peak = old.max() ?? 0
            let values = old.map { peak > 0 ? target * ($0 / peak) : target }
            try volume.write(object, values, replacing: old, "Setting headset volume")
        }

        func setMute(_ muted: Bool) throws {
            guard let mute, let old = mute.values(object) else {
                throw HeadsetAudioError.unavailable("The headset’s native mute control is unavailable.")
            }
            try mute.write(object, old.map { _ in muted ? 1 : 0 }, replacing: old, "Setting headset mute")
        }
    }

    private static func control<T>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                                   _ channels: Int, _ initial: T) -> Control<T>? {
        func usable(_ property: AudioObjectPropertyAddress) -> Bool {
            var property = property
            var settable = DarwinBoolean(false)
            return AudioObjectHasProperty(object, &property)
                && AudioObjectIsPropertySettable(object, &property, &settable) == noErr && settable.boolValue
                && self.property(object, property, initial) != nil
        }

        let main = address(selector, output)
        if usable(main) { return Control(addresses: [main], initial: initial) }
        let elements = (1...channels).map { address(selector, output, UInt32($0)) }
        return elements.allSatisfy(usable) ? Control(addresses: elements, initial: initial) : nil
    }

    static func endpoints() -> [Endpoint]? {
        guard let devices = ids(system, address(kAudioHardwarePropertyDevices)) else { return nil }
        return devices.compactMap { device in
            guard let outputChannels = channels(device, output), outputChannels > 0,
                  let uid = string(device, kAudioDevicePropertyDeviceUID),
                  let name = string(device, kAudioObjectPropertyName),
                  property(device, address(kAudioDevicePropertyDeviceIsAlive), UInt32(0)) == 1 else { return nil }
            let inputChannels = channels(device, input)
            let transport = property(device, address(kAudioDevicePropertyTransportType), UInt32(0)) ?? 0
            let streams = ids(device, address(kAudioDevicePropertyStreams, output)) ?? []
            let formats = streams.compactMap { format($0, kAudioStreamPropertyVirtualFormat) }
            let volume = control(device, kAudioDevicePropertyVolumeScalar, outputChannels, Float(0))
            let mute = control(device, kAudioDevicePropertyMute, outputChannels, UInt32(0))
            let softwareAvailable: Bool
            if #available(macOS 14.2, *), inputChannels == 0, streams.count == 1,
               transport != kAudioDeviceTransportTypeAggregate, transport != kAudioDeviceTransportTypeVirtual,
               let format = formats.first {
                softwareAvailable = isFloatPCM(format)
            } else {
                softwareAvailable = false
            }
            let info = HeadsetAudioDevice(
                uid: uid, name: name, manufacturer: string(device, kAudioObjectPropertyManufacturer) ?? "",
                transport: transportName(transport),
                sampleRate: property(device, address(kAudioDevicePropertyNominalSampleRate), Float64(0)) ?? 0,
                outputChannels: outputChannels, inputChannels: inputChannels ?? -1, outputStreams: streams.count,
                streamFormats: formats.map(formatDescription),
                bufferFrames: property(device, address(kAudioDevicePropertyBufferFrameSize), UInt32(0)),
                nativeVolume: volume != nil, nativeMute: mute != nil,
                canBeDefault: property(device, address(kAudioDevicePropertyDeviceCanBeDefaultDevice, output), UInt32(0)) == 1,
                softwareAvailable: softwareAvailable
            )
            return Endpoint(info: info, object: device, streams: streams, volume: volume, mute: mute)
        }.sorted { $0.info.name.localizedStandardCompare($1.info.name) == .orderedAscending }
    }

    private static func transportName(_ transport: UInt32) -> String {
        switch transport {
        case kAudioDeviceTransportTypeDisplayPort: return "DisplayPort"
        case kAudioDeviceTransportTypeHDMI: return "HDMI"
        case kAudioDeviceTransportTypeUSB: return "USB"
        case kAudioDeviceTransportTypeBuiltIn: return "Built-in"
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE: return "Bluetooth"
        case kAudioDeviceTransportTypeAggregate: return "Aggregate"
        case kAudioDeviceTransportTypeVirtual: return "Virtual"
        default: return String(format: "0x%08X", transport)
        }
    }
}
