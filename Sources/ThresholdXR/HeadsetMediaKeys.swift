import AppKit
import ApplicationServices
import IOKit.hidsystem
import Observation
import ThresholdCore

@MainActor
@Observable
final class HeadsetMediaKeys {
    private static let preference = "headsetAudio.mediaKeys"
    private(set) var isEnabled = UserDefaults.standard.bool(forKey: preference)
    private(set) var needsPermission = false

    @ObservationIgnored private var state = HeadsetAudioState()
    @ObservationIgnored private var port: CFMachPort?
    @ObservationIgnored private var source: CFRunLoopSource?
    @ObservationIgnored private var suspended = false
    @ObservationIgnored private let handle: (HeadsetAudioMediaKey, String) -> Void

    init(handle: @escaping (HeadsetAudioMediaKey, String) -> Void) {
        self.handle = handle
    }

    func setEnabled(_ enabled: Bool) {
        isEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: Self.preference)
        refreshPermission(prompt: enabled)
    }

    func refreshPermission(prompt: Bool = false) {
        guard isEnabled else {
            stop()
            needsPermission = false
            return
        }

        if prompt {
            let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
            guard AXIsProcessTrustedWithOptions(options) else {
                needsPermission = true
                stop()
                return
            }
        } else if !AXIsProcessTrusted() {
            needsPermission = true
            stop()
            return
        }

        if port == nil { install() }
        needsPermission = port == nil
        updateTap()
    }

    func update(_ state: HeadsetAudioState) {
        self.state = state
        updateTap()
    }

    func setSuspended(_ suspended: Bool) {
        self.suspended = suspended
        if suspended { state = HeadsetAudioState() }
        updateTap()
    }

    func stop() {
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        if let port { CFMachPortInvalidate(port) }
        source = nil
        port = nil
    }

    private var shouldListen: Bool {
        isEnabled && !suspended && (state.handlesMediaKey(.volumeUp) || state.handlesMediaKey(.mute))
    }

    private func updateTap() {
        guard let port, CGEvent.tapIsEnabled(tap: port) != shouldListen else { return }
        CGEvent.tapEnable(tap: port, enable: shouldListen)
    }

    private func install() {
        let mask = CGEventMask(1) << NSEvent.EventType.systemDefined.rawValue
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap, eventsOfInterest: mask,
            callback: { _, type, event, userInfo in
                guard let userInfo else { return Unmanaged.passUnretained(event) }
                // Its source is registered only on the main run loop.
                let keyEvent = VolumeKeyEvent(type, event: event)
                let handled = MainActor.assumeIsolated {
                    let monitor = Unmanaged<HeadsetMediaKeys>.fromOpaque(userInfo).takeUnretainedValue()
                    return monitor.filter(type, keyEvent: keyEvent)
                }
                return handled ? nil : Unmanaged.passUnretained(event)
            },
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else { return }
        guard let runLoopSource = CFMachPortCreateRunLoopSource(nil, tap, 0) else {
            CFMachPortInvalidate(tap)
            return
        }

        CGEvent.tapEnable(tap: tap, enable: false)
        CFRunLoopAddSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
        port = tap
        source = runLoopSource
    }

    /// Return true only for events handled by the software controls.
    private func filter(_ type: CGEventType, keyEvent: VolumeKeyEvent?) -> Bool {
        if type == .tapDisabledByTimeout {
            updateTap()
            return false
        }
        guard let keyEvent, shouldListen, let uid = state.selectedUID,
              state.handlesMediaKey(keyEvent.key) else { return false }
        if keyEvent.shouldAdjust { handle(keyEvent.key, uid) }
        return true
    }
}

private struct VolumeKeyEvent: Sendable {
    let key: HeadsetAudioMediaKey
    let shouldAdjust: Bool

    init?(_ type: CGEventType, event: CGEvent) {
        guard type.rawValue == NSEvent.EventType.systemDefined.rawValue,
              event.flags.intersection([.maskAlternate, .maskCommand, .maskControl]).isEmpty,
              let event = NSEvent(cgEvent: event), event.subtype.rawValue == NX_SUBTYPE_AUX_CONTROL_BUTTONS else { return nil }

        let payload = UInt32(truncatingIfNeeded: event.data1)
        switch Int32(payload >> 16) {
        case NX_KEYTYPE_SOUND_UP: key = .volumeUp
        case NX_KEYTYPE_SOUND_DOWN: key = .volumeDown
        case NX_KEYTYPE_MUTE: key = .mute
        default: return nil
        }

        // The auxiliary-control payload packs the key state in bits 8–15.
        // 0xA is down, 0xB is up, and bit 0 marks autorepeat.
        switch (payload >> 8) & 0xFF {
        case 0xA: shouldAdjust = key != .mute || (payload & 1) == 0
        case 0xB: shouldAdjust = false
        default: return nil
        }
    }
}
