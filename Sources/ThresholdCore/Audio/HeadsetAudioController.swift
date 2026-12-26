import CoreAudio
import Foundation

public enum HeadsetAudioMediaKey: Sendable {
    case volumeUp, volumeDown, mute

    func apply(to level: inout HeadsetAudioLevel) {
        switch self {
        case .volumeUp: level.volume += 1.0 / 16
        case .volumeDown: level.volume -= 1.0 / 16
        case .mute: level.muted.toggle()
        }
    }
}

public struct HeadsetAudioState: Equatable, Sendable {
    public enum TapStatus: String, Sendable {
        case idle = "Idle"
        case running = "Running"
        case unavailable = "Unavailable"
        case failed = "Failed"
        case stalled = "Stopped after missing IO callbacks"
    }

    public internal(set) var devices: [HeadsetAudioDevice] = []
    public internal(set) var selectedUID: String?
    public fileprivate(set) var pairedUID: String?
    public internal(set) var defaultOutputUID: String?
    public fileprivate(set) var automaticRouting = false
    public internal(set) var managingOutput = false
    public fileprivate(set) var wantsOutput = false
    public internal(set) var level = HeadsetAudioLevel()
    public internal(set) var tapStatus = TapStatus.idle
    public fileprivate(set) var tapMetrics: HeadsetAudioTapMetrics?
    public fileprivate(set) var routingStatus = "Idle"
    public fileprivate(set) var error: String?

    public init() {}

    public var selectedDevice: HeadsetAudioDevice? {
        devices.first { $0.uid == selectedUID }
    }

    public func handlesMediaKey(_ key: HeadsetAudioMediaKey) -> Bool {
        guard managingOutput, let device = selectedDevice,
              defaultOutputUID == device.uid, device.softwareAvailable else { return false }
        switch key {
        case .volumeUp, .volumeDown: return !device.nativeVolume
        case .mute: return !device.nativeMute
        }
    }
}

/// Threshold XR owns the audio control plane. UI and future dashboard adapters
/// send commands and observe value snapshots; HAL mutations run on one queue.
public final class HeadsetAudioController: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.thresholdxr.headset-audio", qos: .userInitiated)
    private let directory: URL
    private let update: @Sendable (HeadsetAudioState) -> Void

    // The following state is confined to queue.
    private let defaults = UserDefaults.standard
    private var state = HeadsetAudioState()
    private var levels: [String: HeadsetAudioLevel] = [:]
    private var endpoints: [HeadsetHAL.Endpoint] = []
    private var owner: Int32 = -1
    private var server: HeadsetAudioServer?
    private var listeners: [Listener] = []
    private var deviceListeners: [Listener] = []
    private var watchedDevice: AudioDeviceID?
    private var watchedStreams: [AudioStreamID] = []
    private var sessionActive = false
    private var lastSessionReading: DispatchTime?
    private var suppressAutomatic = false
    private var manual = false
    private var sleeping = false
    private var stopped = false
    private var managedUID: String?
    private var managedObject: AudioDeviceID?
    private var journal: HeadsetAudioRoute?
    private var defaultChangeDeadline: DispatchTime?
    private var ownedDisconnect = false
    private var disconnectFallbackUID: String?
    private var tap: (any HeadsetAudioProcessing)?
    private var tapFailed = false
    private var lastCallbackCount: UInt64 = 0
    private var lastCallbackProgress = DispatchTime.now()
    private var nextFormatRefresh: DispatchWorkItem?

    private var journalURL: URL { directory.appending(path: "audio-route.json") }

    public init(directory: URL, onChange: @escaping @Sendable (HeadsetAudioState) -> Void) {
        self.directory = directory
        update = onChange
    }

    public func start() {
        queue.async {
            guard !self.stopped, self.owner == -1 else { return }
            self.loadPreferences()
            do {
                try self.acquireOwnership()
                self.journal = try self.loadJournal()
            } catch {
                self.state.error = error.localizedDescription
                if self.owner >= 0 {
                    close(self.owner)
                    self.owner = -1
                }
            }
            self.installSystemListeners()
            self.refresh()
            if self.owner >= 0 {
                do {
                    self.server = try HeadsetAudioServer(url: HeadsetAudioSocket.url(in: self.directory)) { [weak self] in
                        self?.perform($0) ?? HeadsetAudioReport(HeadsetAudioState())
                    }
                } catch {
                    // Only the command line needs this. Audio control still works.
                    NSLog("Headset audio commands are unavailable: %@", error.localizedDescription)
                }
            }
        }
    }

    public func selectOutput(uid: String?) {
        queue.async {
            guard !self.stopped, self.state.pairedUID != uid else { return }
            self.releaseRoute()
            self.state.pairedUID = uid
            self.defaults.set(uid, forKey: "headsetAudio.outputUID")
            self.tapFailed = false
            self.state.error = nil
            self.refresh()
        }
    }

    public func setAutomaticRouting(_ enabled: Bool) {
        queue.async {
            guard !self.stopped else { return }
            self.state.automaticRouting = enabled
            self.defaults.set(enabled, forKey: "headsetAudio.automaticRouting")
            self.suppressAutomatic = false
            self.refresh()
        }
    }

    /// Pass true for an active immersive session, false for a confirmed end,
    /// or nil for a temporarily unavailable runtime status.
    public func observeSession(active: Bool?) {
        queue.async {
            guard !self.stopped, !self.sleeping else { return }
            if let active {
                self.lastSessionReading = .now()
                self.sessionActive = active
            } else if let last = self.lastSessionReading, DispatchTime.now() > last + .seconds(10) {
                self.sessionActive = false
            }
            if !self.sessionActive { self.suppressAutomatic = false }
            self.refresh()
        }
    }

    public func useHeadsetOutput() {
        queue.async {
            guard !self.stopped else { return }
            self.manual = true
            self.suppressAutomatic = false
            self.tapFailed = false
            self.state.error = nil
            self.refresh()
        }
    }

    public func restoreOutput() {
        queue.async {
            guard !self.stopped else { return }
            self.manual = false
            self.suppressAutomatic = self.sessionActive
            self.state.error = nil
            self.releaseRoute()
            self.refresh()
        }
    }

    public func setVolume(_ volume: Float) { changeLevel { $0.volume = volume } }
    public func setMuted(_ muted: Bool) { changeLevel { $0.muted = muted } }

    /// Revalidate the route on the audio queue and apply relative steps there
    /// so held keys work even when the UI has yet to display the latest level.
    public func handleMediaKey(_ key: HeadsetAudioMediaKey, outputUID: String) {
        changeLevel(mediaKey: (key, outputUID)) { key.apply(to: &$0) }
    }

    public func retryProcessing() {
        queue.async {
            guard !self.stopped else { return }
            self.stopTap()
            self.tapFailed = false
            self.state.error = nil
            self.refresh()
        }
    }

    public func setSleeping(_ sleeping: Bool) {
        queue.async {
            guard !self.stopped, self.sleeping != sleeping else { return }
            self.sleeping = sleeping
            self.sessionActive = false
            self.lastSessionReading = nil
            self.tapFailed = false
            self.refresh()
        }
    }

    /// Runs a command-line request and reports the state it leaves.
    func perform(_ command: HeadsetAudioCommand) -> HeadsetAudioReport {
        switch command {
        case .status: break
        case .mute:
            setMuted(true)
            // A mute saved earlier changes nothing above, and is silent only
            // while Threshold XR controls the output.
            queue.async {
                guard !self.stopped, self.managedUID == nil, let uid = self.state.selectedUID,
                      self.defaultUID() == uid else { return }
                self.manual = true
                self.suppressAutomatic = false
                self.tapFailed = false
                self.state.error = nil
                self.refresh()
            }
        case .unmute: setMuted(false)
        case .volume(let volume): setVolume(volume)
        case .use: useHeadsetOutput()
        case .release: restoreOutput()
        }
        return queue.sync { HeadsetAudioReport(state) }
    }

    /// The app calls this during normal termination, before its process exits.
    public func shutdown() {
        queue.sync {
            guard !stopped else { return }
            stopped = true
            server?.stop()
            server = nil
            nextFormatRefresh?.cancel()
            removeListeners(deviceListeners)
            removeListeners(listeners)
            releaseRoute()
            if owner >= 0 {
                close(owner)
                owner = -1
            }
        }
    }

    private func changeLevel(mediaKey: (HeadsetAudioMediaKey, String)? = nil,
                             _ change: @escaping @Sendable (inout HeadsetAudioLevel) -> Void) {
        queue.async {
            guard !self.stopped, self.owner >= 0, let uid = self.state.selectedUID,
                  let endpoint = self.endpoint(uid) else { return }
            if let (key, expectedUID) = mediaKey {
                guard uid == expectedUID, self.managedUID == uid, self.defaultChangeDeadline == nil,
                      !self.sleeping, self.state.handlesMediaKey(key),
                      self.defaultUID() == uid else { return }
            }
            var level = self.state.level
            change(&level)
            let old = self.state.level
            guard level != old else { return }
            self.state.error = nil
            if self.managedUID != uid {
                self.saveLevel(level, uid: uid)
                self.tapFailed = false
                if self.defaultUID() == uid { self.manual = true }
                self.refresh()
                return
            }
            do {
                if endpoint.info.nativeVolume, level.volume != old.volume {
                    try endpoint.setVolume(level.volume)
                }
                if endpoint.info.nativeMute, level.muted != old.muted {
                    try endpoint.setMute(level.muted)
                }
                self.state.level = level
                self.saveLevel(level, uid: uid)
                self.applyProcessing(endpoint, level: level)
            } catch { self.state.error = error.localizedDescription }
            self.publish()
        }
    }

    private func refresh() {
        guard !stopped else { return }
        guard let endpoints = HeadsetHAL.endpoints() else {
            // A failed enumeration is not evidence that the headset unplugged.
            if sleeping { releaseRoute() }
            publish()
            return
        }
        let oldEndpoint = endpoint(managedUID)
        self.endpoints = endpoints
        state.devices = endpoints.map(\.info)
        state.selectedUID = state.pairedUID ?? HeadsetAudioDevice.suggestedUID(in: state.devices)
        let selected = endpoint(state.selectedUID)
        watch(selected)
        let current = defaultUID()
        state.defaultOutputUID = current

        guard owner >= 0 else { publish(); return }
        if let deadline = defaultChangeDeadline {
            if current == managedUID {
                defaultChangeDeadline = nil
                state.routingStatus = selected.map { "Routed to \($0.info.name)" } ?? "Using headset output"
            } else if DispatchTime.now() < deadline, current == nil || current == journal?.previous,
                      wantsOutput, selected?.object == managedObject {
                state.routingStatus = "Switching to headset output"
                publish()
                return
            } else if DispatchTime.now() >= deadline || (current != nil && current != journal?.previous) {
                defaultChangeDeadline = nil
            }
        }
        if let managedUID, endpoint(managedUID) == nil {
            ownedDisconnect = true
            disconnectFallbackUID = current != managedUID ? current : nil
            releaseRoute()
        } else if let managedUID, let current, current != managedUID, defaultChangeDeadline == nil {
            // A user or another app changed the output while our target was
            // still present. Give up ownership for the current session.
            manual = false
            suppressAutomatic = sessionActive
            releaseRoute()
            state.routingStatus = "Output changed outside Threshold XR"
            state.wantsOutput = false
        } else if let managedUID, managedUID != state.selectedUID || managedObject != selected?.object {
            releaseRoute()
        }
        if managedUID == nil { recoverRoute() }

        if !wantsOutput {
            if managedUID != nil || tapFailed || state.wantsOutput { releaseRoute() }
            state.level = selected.map { levels[$0.info.uid] ?? $0.nativeLevel() } ?? HeadsetAudioLevel()
        } else if let selected {
            if managedUID == nil { state.level = levels[selected.info.uid] ?? selected.nativeLevel() }
            if managedUID == nil && journal == nil {
                acquireRoute(selected)
            } else if managedUID != nil {
                if let oldEndpoint, formatChanged(from: oldEndpoint, to: selected) {
                    stopTap()
                    tapFailed = false
                }
                refreshLevel(selected)
                applyProcessing(selected, level: state.level)
                checkTapProgress()
            }
        } else {
            state.level = state.selectedUID.flatMap { levels[$0] } ?? HeadsetAudioLevel()
            if journal == nil { state.routingStatus = "Waiting for the paired headset output" }
        }
        publish()
    }

    private var wantsOutput: Bool {
        !sleeping && (manual || (state.automaticRouting && sessionActive && !suppressAutomatic))
    }

    private func acquireRoute(_ endpoint: HeadsetHAL.Endpoint) {
        let uid = endpoint.info.uid
        guard let old = defaultUID() else {
            state.routingStatus = "Waiting for macOS to choose a default output"
            return
        }
        guard old == uid || endpoint.info.canBeDefault else {
            state.routingStatus = "This device cannot be the macOS default output"
            return
        }

        let level = levels[uid] ?? endpoint.nativeLevel()
        if old != uid, !reconcileTap(endpoint, level: level) {
            state.routingStatus = "Waiting for software audio before switching output"
            return
        }
        do {
            if let saved = levels[uid] {
                let hardware = endpoint.nativeLevel()
                if endpoint.info.nativeMute, saved.muted, !hardware.muted { try endpoint.setMute(true) }
                if endpoint.info.nativeVolume, saved.volume != hardware.volume { try endpoint.setVolume(saved.volume) }
                if old == uid { _ = reconcileTap(endpoint, level: saved) }
                if endpoint.info.nativeMute, !saved.muted, hardware.muted, !tapFailed { try endpoint.setMute(false) }
            }
            if old != uid {
                let route = HeadsetAudioRoute(previous: old, headset: uid)
                try saveJournal(route)
                journal = route
                // Respect a route change that happened while configuring the tap.
                guard defaultUID() == old else {
                    throw HeadsetAudioError.unavailable("The default output changed while Threshold XR was preparing headset audio.")
                }
                try HeadsetHAL.setDefault(endpoint)
                defaultChangeDeadline = .now() + .seconds(2)
            }
            managedUID = uid
            managedObject = endpoint.object
            if defaultUID() == uid { defaultChangeDeadline = nil }
            if defaultChangeDeadline != nil {
                state.routingStatus = "Switching to headset output"
            } else {
                state.routingStatus = old == uid ? "Using the current headset output" : "Routed to \(endpoint.info.name)"
            }
            state.level = level
        } catch {
            state.error = error.localizedDescription
            releaseRoute()
            manual = false
            suppressAutomatic = sessionActive
        }
    }

    private func releaseRoute() {
        // A HAL write can still be pending when the session ends. Give it a
        // short opportunity to settle before deciding whether we own the route.
        if let route = journal, defaultChangeDeadline != nil {
            for _ in 0..<10 {
                guard defaultUID() == route.previous else { break }
                Thread.sleep(forTimeInterval: 0.025)
            }
        }
        defaultChangeDeadline = nil
        // Move default-output clients away before releasing tap attenuation.
        recoverRoute()
        stopTap()
        managedUID = nil
        managedObject = nil
        tapFailed = false
        if journal == nil { state.routingStatus = "Idle" }
    }

    private func recoverRoute() {
        guard let journal else { return }
        let available = Set(endpoints.map(\.info.uid))
        let current = defaultUID()
        if ownedDisconnect, let current, current != journal.headset {
            if let fallback = disconnectFallbackUID, fallback != current { ownedDisconnect = false }
            disconnectFallbackUID = current
        }
        switch journal.recovery(current: current, available: available, ownsDisconnect: ownedDisconnect) {
        case .restore:
            guard let previous = endpoint(journal.previous) else { return }
            do {
                if current != journal.previous {
                    state.routingStatus = "Restoring the previous output"
                    try HeadsetHAL.setDefault(previous)
                    // Keep the journal until the new default is observable.
                    for _ in 0..<10 {
                        if defaultUID() == journal.previous { break }
                        Thread.sleep(forTimeInterval: 0.025)
                    }
                }
                if defaultUID() == journal.previous { try clearJournal() }
            } catch { state.error = error.localizedDescription }
        case .deferUntilAvailable:
            state.routingStatus = "Waiting to restore the previous output"
        case .relinquish:
            do { try clearJournal() } catch { state.error = error.localizedDescription }
        }
    }

    private func refreshLevel(_ endpoint: HeadsetHAL.Endpoint) {
        let hardware = endpoint.nativeLevel()
        var level = levels[endpoint.info.uid] ?? hardware
        if endpoint.info.nativeVolume { level.volume = hardware.volume }
        if endpoint.info.nativeMute { level.muted = hardware.muted }
        if levels[endpoint.info.uid] != level { saveLevel(level, uid: endpoint.info.uid) }
        state.level = level
    }

    private func applyProcessing(_ endpoint: HeadsetHAL.Endpoint, level: HeadsetAudioLevel) {
        if !reconcileTap(endpoint, level: level) { leaveFailedRoute() }
    }

    private func leaveFailedRoute() {
        guard journal != nil, managedUID != nil else { return }
        recoverRoute()
        managedUID = nil
        managedObject = nil
    }

    @discardableResult
    private func reconcileTap(_ endpoint: HeadsetHAL.Endpoint, level: HeadsetAudioLevel) -> Bool {
        let gain = !endpoint.info.nativeMute && level.muted ? 0 : (endpoint.info.nativeVolume ? 1 : level.volume)
        guard gain != 1 else {
            stopTap()
            tapFailed = false
            return true
        }
        guard !tapFailed else { return false }
        guard #available(macOS 14.2, *) else {
            state.tapStatus = .unavailable
            state.error = "Software control requires macOS 14.2 or later."
            tapFailed = true
            return false
        }
        if let tap {
            tap.setGain(gain)
        } else {
            do {
                let tap = try HeadsetAudioTap(endpoint: endpoint, gain: gain)
                self.tap = tap
                lastCallbackCount = 0
                lastCallbackProgress = .now()
                state.tapStatus = .running
            } catch {
                tapFailed = true
                state.tapStatus = .failed
                state.error = error.localizedDescription
                return false
            }
        }
        return true
    }

    private func checkTapProgress() {
        guard let metrics = tap?.metrics else { return }
        if lastCallbackCount != metrics.callbacks {
            lastCallbackCount = metrics.callbacks
            lastCallbackProgress = .now()
        } else if DispatchTime.now() > lastCallbackProgress + .seconds(5) {
            leaveFailedRoute()
            stopTap()
            tapFailed = true
            state.tapStatus = .stalled
            state.error = "The audio tap stopped responding. Check System Audio Recording permission and retry."
        }
    }

    private func stopTap() {
        if let metrics = tap?.metrics { state.tapMetrics = metrics }
        tap = nil
        state.tapStatus = .idle
    }

    private func publish() {
        state.managingOutput = managedUID != nil && defaultChangeDeadline == nil
        state.wantsOutput = wantsOutput
        state.defaultOutputUID = defaultUID()
        if let metrics = tap?.metrics { state.tapMetrics = metrics }
        update(state)
    }

    private func endpoint(_ uid: String?) -> HeadsetHAL.Endpoint? {
        endpoints.first { $0.info.uid == uid }
    }

    private func defaultUID() -> String? {
        HeadsetHAL.defaultOutput.flatMap { HeadsetHAL.string($0, kAudioDevicePropertyDeviceUID) }
    }

    private func loadPreferences() {
        state.pairedUID = defaults.string(forKey: "headsetAudio.outputUID")
        state.automaticRouting = defaults.bool(forKey: "headsetAudio.automaticRouting")
        if let data = defaults.data(forKey: "headsetAudio.levels"),
           let saved = try? JSONDecoder().decode([String: HeadsetAudioLevel].self, from: data) {
            levels = saved.mapValues { HeadsetAudioLevel(volume: $0.volume, muted: $0.muted) }
        }
    }

    private func saveLevel(_ level: HeadsetAudioLevel, uid: String) {
        levels[uid] = level
        if let data = try? JSONEncoder().encode(levels) { defaults.set(data, forKey: "headsetAudio.levels") }
    }

    private func acquireOwnership() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let fd = open(directory.appending(path: "owner.lock").path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            throw HeadsetAudioError.unavailable("Another Threshold XR instance is managing headset audio.")
        }
        owner = fd
    }

    private func loadJournal() throws -> HeadsetAudioRoute? {
        do { return try JSONDecoder().decode(HeadsetAudioRoute.self, from: Data(contentsOf: journalURL)) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
    }

    private func saveJournal(_ route: HeadsetAudioRoute) throws {
        try JSONEncoder().encode(route).write(to: journalURL, options: .atomic)
    }

    private func clearJournal() throws {
        try FileManager.default.removeItem(at: journalURL)
        journal = nil
        ownedDisconnect = false
        disconnectFallbackUID = nil
        state.routingStatus = "Idle"
    }

    private struct Listener {
        let object: AudioObjectID
        let property: AudioObjectPropertyAddress
        let block: AudioObjectPropertyListenerBlock
    }

    private func listen(_ object: AudioObjectID, _ property: AudioObjectPropertyAddress,
                        action: @escaping @Sendable (HeadsetAudioController) -> Void) -> Listener? {
        var property = property
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self, !self.stopped else { return }
            action(self)
        }
        guard AudioObjectAddPropertyListenerBlock(object, &property, queue, block) == noErr else { return nil }
        return Listener(object: object, property: property, block: block)
    }

    private func removeListeners(_ registered: [Listener]) {
        for listener in registered {
            var property = listener.property
            AudioObjectRemovePropertyListenerBlock(listener.object, &property, queue, listener.block)
        }
    }

    private func installSystemListeners() {
        listeners = [
            listen(HeadsetHAL.system, HeadsetHAL.address(kAudioHardwarePropertyDevices)) { $0.refresh() },
            listen(HeadsetHAL.system, HeadsetHAL.address(kAudioHardwarePropertyDefaultOutputDevice)) { $0.refresh() },
            listen(HeadsetHAL.system, HeadsetHAL.address(kAudioHardwarePropertyServiceRestarted)) { controller in
                controller.stopTap()
                controller.tapFailed = false
                controller.removeListeners(controller.deviceListeners)
                controller.deviceListeners = []
                controller.watchedDevice = nil
                controller.watchedStreams = []
                controller.removeListeners(controller.listeners)
                controller.installSystemListeners()
                controller.refresh()
            },
        ].compactMap { $0 }
    }

    private func watch(_ endpoint: HeadsetHAL.Endpoint?) {
        let streams = endpoint?.streams ?? []
        guard watchedDevice != endpoint?.object || watchedStreams != streams else { return }
        removeListeners(deviceListeners)
        deviceListeners = []
        watchedDevice = endpoint?.object
        watchedStreams = streams
        guard let endpoint else { return }
        let device = endpoint.object
        deviceListeners = [
            listen(device, HeadsetHAL.address(kAudioDevicePropertyDeviceIsAlive)) { $0.refresh() },
            listen(device, HeadsetHAL.address(kAudioDevicePropertyNominalSampleRate)) { $0.scheduleFormatRefresh() },
            listen(device, HeadsetHAL.address(kAudioDevicePropertyStreams, HeadsetHAL.output)) { $0.scheduleFormatRefresh() },
            listen(device, HeadsetHAL.address(kAudioDevicePropertyStreamConfiguration, HeadsetHAL.output)) { $0.scheduleFormatRefresh() },
            listen(device, HeadsetHAL.address(kAudioDevicePropertyStreamConfiguration, HeadsetHAL.input)) { $0.scheduleFormatRefresh() },
        ].compactMap { $0 }
        for stream in streams {
            if let listener = listen(stream, HeadsetHAL.address(kAudioStreamPropertyVirtualFormat), action: { $0.scheduleFormatRefresh() }) {
                deviceListeners.append(listener)
            }
        }
    }

    private func formatChanged(from old: HeadsetHAL.Endpoint, to new: HeadsetHAL.Endpoint) -> Bool {
        old.streams != new.streams || old.info.streamFormats != new.info.streamFormats
            || old.info.sampleRate != new.info.sampleRate || old.info.inputChannels != new.info.inputChannels
            || old.info.outputChannels != new.info.outputChannels
    }

    private func scheduleFormatRefresh() {
        nextFormatRefresh?.cancel()
        let task = DispatchWorkItem { [weak self] in self?.refresh() }
        nextFormatRefresh = task
        queue.asyncAfter(deadline: .now() + .milliseconds(150), execute: task)
    }
}
