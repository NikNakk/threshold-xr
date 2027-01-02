import Foundation
import Testing
@testable import ThresholdCore

/// Trimmed from the real service log of 7 November 2026: the compositor
/// failed to set 90 Hz, then the retry could not claim the USB interface.
let failedRunLog = """
 INFO [ipc_server_main_common] Monado(XRT) by Collabora et al 'v25.1.0-2479-gae2b6d059' starting up...
 INFO [ipc_server_main_common] Server exiting: '0'
 INFO [ipc_server_main_common] Monado(XRT) by Collabora et al 'v25.1.0-2487-g5559edb41' starting up...
DEBUG [pssense_create_internal] PlayStation Sense controller found
\tResult: XRT_SUCCESS
ERROR [apply_refresh] WSI physical mode did not settle at 90.000 Hz
ERROR [init_window] Could not apply WSI startup refresh 90 Hz
ERROR [comp_main_create_system_compositor] Failed to init compositor 0x7cae364000
ERROR [ipc_server_main_common] ipc_server_init_system_if_available_locked failed: XRT_ERROR_VULKAN [x.c:1240]
ERROR [psvr2_usb_open] Failed to claim USB status interface
ERROR [psvr2_open_system_impl] PSVR2 HMD device creation failed
 INFO [ipc_server_main_common] Server exiting: '0'
"""

@Suite("Monado run log")
struct MonadoRunLogTests {
    @Test func reportsOnlyTheLastRunInPriorityOrder() throws {
        let report = try #require(MonadoRunLog.parseLastRun(failedRunLog))
        #expect(report.buildTag == "v25.1.0-2487-g5559edb41")
        #expect(report.ended)
        #expect(report.problems.first?.summary.contains("refresh rate") == true)
        #expect(report.problems.first?.logLine.contains("did not settle at 90.000 Hz") == true)
        #expect(report.problems.contains { $0.summary.contains("USB interfaces") })
        #expect(report.problems.contains { $0.summary.contains("Vulkan") })
    }

    @Test func saysWhenTheHeadsetsDisplayIsMissing() throws {
        let log = """
         INFO [ipc_server_main_common] Monado(XRT) by Collabora et al 'v25.1.0-2487-g5559edb41' starting up...
         WARN [wait_for_late_display] The Pico Neo 3 Link's display did not appear within 5 s; is its DisplayPort cable connected?
        """
        let report = try #require(MonadoRunLog.parseLastRun(log))
        #expect(report.problems.map(\.summary) == ["The headset is on USB, but the Mac does not see its display. Check its DisplayPort or HDMI cable."])
    }

    @Test func saysWhenTheRiftSCamerasCannotBeUsed() throws {
        func problems(_ line: String) throws -> [String] {
            let log = " INFO [ipc_server_main_common] Monado(XRT) by Collabora et al 'v1.0.0' starting up...\n" + line + "\n"
            return try #require(MonadoRunLog.parseLastRun(log)).problems.map(\.summary)
        }
        let denied = try problems(" WARN [find_camera] Monado may not use the camera, so the Rift S tracks rotation only. Allow it in System Settings, Privacy & Security, Camera.")
        #expect(denied.count == 1 && denied.first?.contains("Privacy & Security") == true)
        let asking = try problems(" WARN [find_camera] macOS is asking whether Monado may use the camera. Until you allow it, the Rift S tracks rotation only.")
        #expect(asking.count == 1 && asking.first?.contains("is asking") == true)
        let allowed = try problems(" WARN [find_camera] macOS is asking whether Monado may use the camera. Until you allow it, the Rift S tracks rotation only.\n INFO [rift_s_system_update_camera] The Rift S cameras are here: tracking position.")
        #expect(allowed.isEmpty)
        let lost = try problems(" WARN [rift_s_system_update_camera] Lost the Rift S cameras: tracking rotation only until they are back.")
        #expect(lost.count == 1 && lost.first?.contains("USB 3") == true)
    }

    @Test func followsAHeadsetOverWiFi() throws {
        func wireless(_ lines: String...) throws -> MonadoRunReport.WirelessState? {
            let start = " INFO [ipc_server_main_common] Monado(XRT) by Collabora et al 'v1.0.0' starting up..."
            return try #require(MonadoRunLog.parseLastRun(([start] + lines).joined(separator: "\n"))).wireless
        }
        let waiting = " INFO [alvr_create_devices] ALVR: Waiting for a headset, 1824x1920 per eye at 72 Hz and 80 Mbit/s"
        let asking = " WARN [name_untrusted] ALVR: Headset '1234.client' wants to connect; add it to ALVR_HEADSETS to allow it"
        let connected = " INFO [on_connected] ALVR: Headset connected: Pico Neo 3, 1824x1920 per eye at 72 Hz"
        let gone = " INFO [on_disconnected] ALVR: Headset disconnected after 351 frames, 0 not sent, encoding took 13.1 ms"
        #expect(try wireless() == nil, "this run plays on something else")
        #expect(try wireless(waiting) == .init())
        #expect(try wireless(waiting, asking, asking) == .init(asking: ["1234.client"]))
        #expect(try wireless(waiting, connected) == .init(connected: "Pico Neo 3"))
        #expect(try wireless(waiting, connected, gone) == .init())
        #expect(try wireless(waiting, connected, gone, connected)?.connected == "Pico Neo 3")
        #expect(try wireless(waiting, asking.replacingOccurrences(of: "1234.client", with: "1234.client,5678.client")) == .init(),
                "one that could let in another is never offered")
    }

    @Test func saysWhenTheWiFiPartIsMissing() throws {
        let log = """
         INFO [ipc_server_main_common] Monado(XRT) by Collabora et al 'v1.0.0' starting up...
        ERROR [alvr_api_load] ALVR's library is not installed: dlopen(libalvr_server_core.dylib, 0x0006): tried: 'libalvr_server_core.dylib' (no such file)
        """
        let report = try #require(MonadoRunLog.parseLastRun(log))
        #expect(report.problems.first?.summary.contains("Wi-Fi") == true)
        #expect(report.wireless == nil)
    }

    @Test func aLineIsReportedOnce() throws {
        let log = """
         INFO [ipc_server_main_common] Monado(XRT) by Collabora et al 'v25.1.0-2487-g5559edb41' starting up...
         WARN [wait_for_late_display] The Rift S's display did not appear within 5 s; is its DisplayPort cable connected?
        """
        let report = try #require(MonadoRunLog.parseLastRun(log))
        #expect(report.problems.count == 1 && report.problems.first?.summary.contains("Headset page") == true)
    }

    @Test func cleanRunHasNoProblems() throws {
        let clean = """
         INFO [ipc_server_main_common] Monado(XRT) by Collabora et al 'v25.1.0-2487-g5559edb41' starting up...
         WARN [psvr2_sense_tracking_start] EXPERIMENTAL: tracking started
         INFO [delayed_exit_thread] All clients disconnected for 5000 milliseconds, shutting down.
        """
        let report = try #require(MonadoRunLog.parseLastRun(clean))
        #expect(!report.hasProblems)
        #expect(!report.ended)
    }

    @Test func unknownErrorsStillSurface() throws {
        let text = " INFO [x] Monado(XRT) by Collabora et al 'v1.0.0' starting up...\nERROR [foo] something new broke\n"
        #expect(MonadoRunLog.parseLastRun(text)?.problems.first?.logLine == "ERROR [foo] something new broke")
    }

    @Test func noRunInLog() {
        #expect(MonadoRunLog.parseLastRun("nothing here\n") == nil)
    }
}

@Suite("Launch follows Monado activation and failures")
@MainActor
struct LaunchActivationTests {
    @Test func serviceRunCountMarksBriefConnection() async throws {
        let home = try TemporaryDirectory()
        let script = try home.write("app.sh", "#!/bin/sh\nexec sleep 30\n", executable: true)
        let coordinator = LaunchCoordinator(
            launcher: DirectLauncher(environment: ["PATH": "/usr/bin:/bin"]),
            crashFinder: CrashReportFinder(directories: []),
            logDirectory: home.url.appending(path: "logs"),
            stopGracePeriod: .milliseconds(300), crashReportDelay: .milliseconds(10))

        // Idle before launch (runs = 54 in the idle fixture).
        let before = try await monadoStatus(in: home, running: false)
        let id = try await coordinator.launch(LaunchTarget(id: "a", title: "A", url: script), monado: before)

        // Later: idle again, but launchd has run the service once more and
        // its log reports a failure written after the launch.
        var after = before
        after.job?.runs = 55
        try home.write("monado.log", failedRunLog)
        var report = try #require(MonadoRunLog.parseLastRun(failedRunLog))
        report.logModified = Date()
        after.lastRun = report
        coordinator.observe(after)

        let record = try #require(coordinator.activeRecord(for: "a"))
        #expect(record.phase == .connected)
        #expect(record.monadoProblem?.contains("refresh rate") == true)
        coordinator.stop(id)
        _ = try await waitUntilEnded(coordinator, id)
    }

    @Test func problemsFromBeforeTheLaunchAreIgnored() async throws {
        let home = try TemporaryDirectory()
        let script = try home.write("app.sh", "#!/bin/sh\nexec sleep 30\n", executable: true)
        let coordinator = LaunchCoordinator(
            launcher: DirectLauncher(environment: ["PATH": "/usr/bin:/bin"]),
            crashFinder: CrashReportFinder(directories: []),
            logDirectory: home.url.appending(path: "logs"),
            stopGracePeriod: .milliseconds(300), crashReportDelay: .milliseconds(10))
        var status = try await monadoStatus(in: home, running: false)
        var report = try #require(MonadoRunLog.parseLastRun(failedRunLog))
        report.logModified = Date(timeIntervalSinceNow: -600)
        status.lastRun = report
        let id = try await coordinator.launch(LaunchTarget(id: "a", title: "A", url: script), monado: status)
        coordinator.observe(status)
        #expect(coordinator.activeRecord(for: "a")?.monadoProblem == nil)
        #expect(coordinator.activeRecord(for: "a")?.phase == .running)
        coordinator.stop(id)
        _ = try await waitUntilEnded(coordinator, id)
    }
}
