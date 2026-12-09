import Foundation
import Testing
@testable import ThresholdCore

struct SystemRuntimeRegistrationTests {
    private func runtime(in home: TemporaryDirectory, build: String) throws -> OpenXRRuntimeManifest {
        let root = "Library/Application Support/Threshold XR/Components/monado/\(build)/macos-arm64"
        try home.write("\(root)/lib/libopenxr_monado.dylib", "lib")
        try home.write("\(root)/lib/libmonado.dylib", "lib")
        let url = try home.write("\(root)/share/openxr/1/openxr_monado.json", #"""
            {"file_format_version":"1.0.0","runtime":{"name":"Monado","library_path":"../../../lib/libopenxr_monado.dylib","MND_libmonado_path":"../../../lib/libmonado.dylib"}}
            """#)
        return try #require(OpenXRRuntimeManifest.load(url))
    }

    private func run(_ script: String) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", script]
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
    }

    @Test func registrationFollowsThePinnedMonadoAndKeepsThePreviousFiles() throws {
        let home = try TemporaryDirectory()
        let context = home.context()
        let first = try runtime(in: home, build: "ci-first")
        let system = home.url.appending(path: "system with spaces/openxr/1")
        try home.write("system with spaces/openxr/1/active_runtime.aarch64.json",
            #"{"file_format_version":"1.0.0","runtime":{"name":"Monado","library_path":"/old/libopenxr_monado.dylib"}}"#)
        #expect(try !SystemRuntimeRegistration.sync(first, context: context), "nothing is managed until the user registers")

        try SystemRuntimeRegistration.write(first, context: context)
        let manifest = SystemRuntimeRegistration.manifestURL(context: context)
        try run(SystemRuntimeRegistration.installScript(manifest: manifest, directory: system))
        try run(SystemRuntimeRegistration.installScript(manifest: manifest, directory: system))

        let backups = try FileManager.default.contentsOfDirectory(atPath: system.path).filter { $0.contains("before-threshold-xr") }
        #expect(backups == ["active_runtime.aarch64.json.before-threshold-xr"], "running it again keeps one backup")
        #expect(try String(contentsOf: system.appending(path: backups[0]), encoding: .utf8).contains("/old/"))

        var registration = OpenXRRegistration.discover(context: context, sessionOverride: nil,
                                                       directories: [(system, .localShare)])
        #expect(SystemRuntimeRegistration.isManaged(registration, context: context))
        #expect(registration.systemSelects(first))
        #expect(registration.candidates.allSatisfy { $0.exists })

        let second = try runtime(in: home, build: "ci-second")
        #expect(try SystemRuntimeRegistration.sync(second, context: context))
        #expect(try !SystemRuntimeRegistration.sync(second, context: context))
        registration = OpenXRRegistration.discover(context: context, sessionOverride: nil, directories: [(system, .localShare)])
        #expect(registration.systemSelects(second))
        #expect(!registration.systemSelects(first))
    }

    @Test func registersInTheFolderTheLoaderAlreadyUses() throws {
        let home = try TemporaryDirectory()
        let user = home.url.appending(path: ".config/openxr/1")
        try home.write(".config/openxr/1/active_runtime.json", #"{"runtime":{"name":"Other","library_path":"/x.dylib"}}"#)
        let registration = OpenXRRegistration.discover(context: home.context(), sessionOverride: nil,
            directories: [(user, .userConfig), (URL(fileURLWithPath: "/nonexistent/openxr/1"), .localShare)])
        #expect(SystemRuntimeRegistration.targetDirectory(registration).path == user.path)
        let empty = OpenXRRegistration(sessionOverride: nil, processOverride: nil, candidates: [])
        #expect(SystemRuntimeRegistration.targetDirectory(empty).path == "/usr/local/share/openxr/1")
    }

    @Test func registersForTheUserWithoutAdministratorRights() throws {
        let home = try TemporaryDirectory()
        let context = home.context()
        let first = try runtime(in: home, build: "ci-first")
        try home.write(".config/openxr/1/active_runtime.json", #"{"runtime":{"name":"Other","library_path":"/x.dylib"}}"#)
        try SystemRuntimeRegistration.write(first, context: context)
        try SystemRuntimeRegistration.registerForUser(context: context)
        try SystemRuntimeRegistration.registerForUser(context: context)

        let user = SystemRuntimeRegistration.userDirectory(context: context)
        #expect(user.path == home.url.appending(path: ".config/openxr/1").path)
        let names = try FileManager.default.contentsOfDirectory(atPath: user.path).sorted()
        #expect(names == ["active_runtime.aarch64.json", "active_runtime.json", "active_runtime.json.before-threshold-xr"])
        // The user's folder comes before every system location, which keep their registration.
        let system = home.url.appending(path: "system/openxr/1")
        try home.write("system/openxr/1/active_runtime.json", #"{"runtime":{"name":"Other","library_path":"/y.dylib"}}"#)
        let registration = OpenXRRegistration.discover(context: context, sessionOverride: nil,
                                                       directories: [(user, .userConfig), (system, .localShare)])
        #expect(SystemRuntimeRegistration.isManaged(registration, context: context))
        #expect(registration.systemSelects(first))
        #expect(SystemRuntimeRegistration.systemDirectory(registration).path == system.path)
    }

    @Test func administratorScriptRunsTheSameShellScript() throws {
        let home = try TemporaryDirectory()
        let manifest = try home.write("Support \"quoted\" \\ dir/active_runtime.json", "{}")
        let directory = home.url.appending(path: "it's \"system\"/openxr/1")
        let script = SystemRuntimeRegistration.installScript(manifest: manifest, directory: directory)
        let source = SystemRuntimeRegistration.administratorAppleScript(script, prompt: "Link “x”.\nKeep \\ backups.")
        #expect(source.hasPrefix("do shell script \""))
        #expect(source.hasSuffix(" with administrator privileges"))
        #expect(!source.contains("\n"), "line breaks are escaped inside the AppleScript strings")
        // Without the administrator clause, the AppleScript runs here and must link the files
        // exactly as the shell script does.
        let file = try home.write("register.applescript", source.replacingOccurrences(of: " with administrator privileges", with: ""))
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = [file.path]
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
        for name in ["active_runtime.json", "active_runtime.aarch64.json"] {
            #expect(try FileManager.default.destinationOfSymbolicLink(atPath: directory.appending(path: name).path) == manifest.path)
        }
    }
}
