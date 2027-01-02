import Foundation

/// What Monado's service log says about its most recent run.
///
/// The log has no timestamps, so a run is the text after the last
/// "starting up..." line Monado prints at startup.
public struct MonadoRunReport: Sendable, Equatable {
    /// The build tag the run reported, e.g. `v25.1.0-2487-g5559edb41`.
    public var buildTag: String?
    /// Whether the run reached "Server exiting".
    public var ended: Bool
    /// Plain-language problems recognised in the run, most important first.
    public var problems: [Problem]
    /// What a headset over Wi-Fi is doing, if the run asked for one.
    public var wireless: WirelessState?
    /// When the log was last written.
    public var logModified: Date?

    public struct Problem: Sendable, Equatable, Hashable {
        public var summary: String
        /// The log line it came from.
        public var logLine: String
    }

    public var hasProblems: Bool { !problems.isEmpty }

    public struct WirelessState: Sendable, Equatable {
        /// The model of the headset that is connected, as it calls itself.
        public var connected: String?
        /// Headsets that tried to connect and have not been allowed to, by their names in ALVR.
        public var asking: [String] = []

        public init(connected: String? = nil, asking: [String] = []) {
            self.connected = connected
            self.asking = asking
        }
    }
}

public enum MonadoRunLog {
    /// Known failure lines, with what they mean. Order sets priority.
    static let knownProblems: [(needle: String, summary: String)] = [
        ("WSI physical mode did not settle", "The compositor could not switch the headset display to the requested refresh rate."),
        ("Failed to init compositor", "Monado's compositor failed to start, so applications get no XR system."),
        ("Failed to claim USB", "Monado could not claim one of the headset's USB interfaces; a previous attempt or another app may still hold it."),
        ("HMD device creation failed", "Monado could not open the headset."),
        ("Failed to initialise Oculus Rift S driver", "Monado could not start the Rift S."),
        ("Could not open HID interface", "Monado could not open the headset over USB; another app may be using it."),
        ("The Rift S's display did not appear", "The Rift S is on USB, but the Mac does not show its display. Check its DisplayPort cable, and Display on the Headset page."),
        ("Monado may not use the camera", "macOS does not let Monado use the Rift S's cameras, so games can't tell where your head and controllers are. Allow Monado in System Settings › Privacy & Security › Camera."),
        ("macOS is asking whether Monado may use the camera", "macOS is asking whether Monado may use the camera. Allow it, so games can tell where your head and controllers are."),
        ("Lost the Rift S cameras", "The Rift S's cameras stopped. Check that its USB cable is in a USB 3 port."),
        ("ALVR's library is not installed", "The part that plays over Wi-Fi is missing. Install the VR components again from Components."),
        ("'s display did not appear", "The headset is on USB, but the Mac does not see its display. Check its DisplayPort or HDMI cable."),
        ("ipc_client_check_git_tag", "An application's Monado client does not match the installed service's build."),
        ("XRT_ERROR_DEVICE_CREATION_FAILED", "Monado could not create the headset device."),
        ("XRT_ERROR_VULKAN", "Monado's Vulkan setup failed."),
    ]

    public static func lastRun(in url: URL, maxBytes: Int = 512 * 1024) -> MonadoRunReport? {
        guard let text = FileProbe.tail(url, maxBytes: maxBytes) else { return nil }
        var report = parseLastRun(text)
        report?.logModified = FileProbe.modificationDate(url)
        return report
    }

    public static func parseLastRun(_ text: String) -> MonadoRunReport? {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: true)
        guard let start = lines.lastIndex(where: { $0.contains("starting up...") }) else { return nil }
        let run = lines[start...]

        var tag: String?
        if let quoteStart = run.first?.firstIndex(of: "'"),
           let quoteEnd = run.first?[run.first!.index(after: quoteStart)...].firstIndex(of: "'") {
            tag = String(run.first![run.first!.index(after: quoteStart)..<quoteEnd])
        }

        var problems: [MonadoRunReport.Problem] = []
        // The Rift S's cameras can come later, such as once you allow them.
        let camerasStarted = run.lastIndex { $0.contains("The Rift S cameras are here") }
        for (needle, summary) in knownProblems {
            let about = needle.contains("camera") ? run[(camerasStarted ?? run.startIndex)...] : run
            // The first summary that fits a line is the most specific.
            if let line = about.first(where: { $0.contains(needle) })?.trimmingCharacters(in: .whitespaces),
               !problems.contains(where: { $0.summary == summary || $0.logLine == line }) {
                problems.append(.init(summary: summary, logLine: line))
            }
        }
        // Any other ERROR line still counts, shown as-is.
        if problems.isEmpty, let line = run.first(where: { $0.hasPrefix("ERROR") }) {
            problems.append(.init(summary: "Monado reported an error.", logLine: line.trimmingCharacters(in: .whitespaces)))
        }
        return MonadoRunReport(
            buildTag: tag,
            ended: run.contains { $0.contains("Server exiting") },
            problems: problems,
            wireless: wirelessState(run),
            logModified: nil
        )
    }

    private static func wirelessState(_ run: ArraySlice<Substring>) -> MonadoRunReport.WirelessState? {
        let lines = run.compactMap { line in line.range(of: "ALVR: ").map { line[$0.upperBound...] } }
        guard let first = lines.firstIndex(where: { $0.hasPrefix("Waiting for a headset") }) else { return nil }
        var state = MonadoRunReport.WirelessState()
        for line in lines[first...] {
            if line.hasPrefix("Headset connected: ") {
                // After the model and a comma comes the picture's size.
                let text = line.dropFirst("Headset connected: ".count)
                state.connected = text.range(of: ", ", options: .backwards).map { String(text[..<$0.lowerBound]) } ?? String(text)
            } else if line.hasPrefix("Headset disconnected") {
                state.connected = nil
            } else if line.hasPrefix("Headset '"), let end = line.range(of: "' wants to connect") {
                let name = String(line[..<end.lowerBound].dropFirst("Headset '".count))
                if WirelessHeadsets.isName(name), !state.asking.contains(name) { state.asking.append(name) }
            }
        }
        return state
    }
}
